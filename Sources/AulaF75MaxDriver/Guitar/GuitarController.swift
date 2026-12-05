import AppKit
import AulaCore
import CoreAudio
import Foundation
import SwiftUI

/// Guitar Mode: listens to the guitar input, shows meters, and (when the
/// lights are on) pulses the keyboard lighting on each strum, brighter for
/// harder strums. Owned by `AppViewModel`; the Guitar page observes it.
@MainActor
final class GuitarController: ObservableObject {
    struct LevelPoint: Sendable {
        let time: Double
        let level: Float
    }

    struct StrumMark: Identifiable, Sendable {
        let id = UUID()
        let time: Double
        let loudness: Float
        let brightness: Int?
        let ignored: Bool
        let sentToKeyboard: Bool
        let date: Date
    }

    nonisolated static let historySeconds = 8.0
    nonisolated static let calibrationSeconds = 8.0
    nonisolated static let autoOffMinutes = 5.0

    // Input
    @Published private(set) var devices: [AudioInputDevice] = []
    @Published var selectedDeviceUID: String? {
        didSet {
            guard selectedDeviceUID != oldValue else { return }
            defaults.set(selectedDeviceUID, forKey: Keys.device)
            if isListening { restartListening() }
        }
    }
    @Published private(set) var isListening = false
    @Published private(set) var isStarting = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var sampleRate: Double = 0

    // Mac audio removal
    @Published var ignoreMacAudio: Bool {
        didSet {
            guard ignoreMacAudio != oldValue else { return }
            defaults.set(ignoreMacAudio, forKey: Keys.ignoreMacAudio)
            if isListening { restartListening() }
        }
    }
    @Published private(set) var capturesMacAudio = false
    @Published private(set) var cancelStatus: LoopbackCanceller.Status?
    @Published private(set) var hasSavedCalibration = false

    // Live
    @Published private(set) var inputLevel: Float = AudioLevel.silence
    @Published private(set) var cleanedLevel: Float = AudioLevel.silence
    @Published private(set) var macLevel: Float?
    @Published private(set) var audioTime = 0.0
    @Published private(set) var isAudioFlowing = false
    @Published private(set) var history: [LevelPoint] = []
    @Published private(set) var strums: [StrumMark] = []
    @Published private(set) var lastStrum: StrumMark?
    /// Share of full colour Follow shows now (0 = dark).
    @Published private(set) var followScale = 0.0
    @Published private(set) var strumCount = 0
    @Published private(set) var learnedHardLevel: Float = StrumLightPlanner.defaultHardLevel

    // Lights
    @Published private(set) var lightsOn = false {
        didSet { app?.guitarModeOn = lightsOn }
    }
    @Published private(set) var lightStats = GuitarLightSender.Stats()
    @Published var color: Color {
        didSet { defaults.set(color.rgb24, forKey: Keys.color); pushColor() }
    }
    @Published var minimumStrength: Float {
        didSet { defaults.set(minimumStrength, forKey: Keys.minimumStrength); pushSettings() }
    }
    @Published var learnsHardLevel: Bool {
        didSet { defaults.set(learnsHardLevel, forKey: Keys.learnsHardLevel); pushSettings() }
    }
    @Published var hardLevel: Float {
        didSet { defaults.set(hardLevel, forKey: Keys.hardLevel); pushSettings() }
    }
    /// How big a jump in level counts as a new strum (dB). Lower catches
    /// strums over a still-ringing chord, but also more noise.
    @Published var strumJump: Float {
        didSet { defaults.set(strumJump, forKey: Keys.strumJump); pushSettings() }
    }
    /// Hits closer than this belong to the same strum (seconds).
    @Published var mergeWindow: Double {
        didSet { defaults.set(mergeWindow, forKey: Keys.mergeWindow); pushSettings() }
    }

    /// Fn+G (once set up) and ⌃⌥⌘G turn Guitar Mode on and off from any app.
    @Published var shortcutEnabled: Bool {
        didSet {
            guard shortcutEnabled != oldValue else { return }
            defaults.set(shortcutEnabled, forKey: Keys.shortcutEnabled)
            shortcutEnabled ? shortcut.register() : shortcut.unregister()
        }
    }

    weak var app: AppViewModel?

    private enum Keys {
        static let device = "guitar.deviceUID"
        static let ignoreMacAudio = "guitar.ignoreMacAudio"
        static let color = "guitar.color"
        static let minimumStrength = "guitar.minimumStrength"
        static let learnsHardLevel = "guitar.learnsHardLevel"
        static let hardLevel = "guitar.hardLevel"
        static let strumJump = "guitar.strumJump"
        static let mergeWindow = "guitar.mergeWindow"
        static let shortcutEnabled = "guitar.shortcutEnabled"
        static func filter(_ uid: String) -> String { "guitar.loopbackFilter.\(uid)" }
    }

    private let defaults = UserDefaults.standard
    private let capture = GuitarAudioCapture()
    private let sender = GuitarLightSender()
    private let processor: GuitarProcessor
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var autoOffTask: Task<Void, Never>?
    private var lastStrumDate = Date()
    private var restoreState: (lighting: LightingSettings, responseLevel: Int, sleepTime: Int)?
    private var terminationObserver: NSObjectProtocol?
    private lazy var shortcut = GuitarShortcut { [weak self] in self?.toggleFromShortcut() }

    init() {
        processor = GuitarProcessor(capture: capture, sender: sender)
        selectedDeviceUID = defaults.string(forKey: Keys.device)
        ignoreMacAudio = defaults.object(forKey: Keys.ignoreMacAudio) as? Bool ?? true
        color = Color(rgb24: defaults.object(forKey: Keys.color) as? Int ?? 0x00A0FF)
        minimumStrength = defaults.object(forKey: Keys.minimumStrength) as? Float ?? -45
        learnsHardLevel = defaults.object(forKey: Keys.learnsHardLevel) as? Bool ?? true
        hardLevel = defaults.object(forKey: Keys.hardLevel) as? Float ?? StrumLightPlanner.defaultHardLevel
        strumJump = defaults.object(forKey: Keys.strumJump) as? Float ?? 6
        mergeWindow = defaults.object(forKey: Keys.mergeWindow) as? Double ?? 0.15
        shortcutEnabled = defaults.object(forKey: Keys.shortcutEnabled) as? Bool ?? true

        processor.onSnapshot = { [weak self] snapshot in
            Task { @MainActor in self?.apply(snapshot) }
        }
        processor.onStrum = { [weak self] report in
            Task { @MainActor in self?.apply(report) }
        }
        processor.onCalibrated = { [weak self] weights in
            Task { @MainActor in self?.saveCalibration(weights) }
        }
        sender.onStats = { [weak self] stats in
            Task { @MainActor in self?.lightStats = stats }
        }
        pushColor()
        refreshDevices()
        watchDevices()
        if shortcutEnabled { shortcut.register() }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutDown() }
        }
    }

    var selectedDeviceName: String? {
        devices.first { $0.id == selectedDeviceUID }?.name
    }

    var plannerSettings: StrumLightPlanner.Settings {
        var settings = StrumLightPlanner.Settings()
        settings.minimumStrength = minimumStrength
        settings.hardStrumLevel = learnsHardLevel ? nil : hardLevel
        settings.mergeWindow = mergeWindow
        return settings
    }

    var detectionSettings: StrumDetector.Settings {
        var settings = StrumDetector.Settings()
        settings.rise = strumJump
        // Quieter than the minimum strength is ignored anyway; the detector
        // listens a little below it so soft strums are measured fully.
        settings.floor = minimumStrength - 5
        // Double triggers inside one strum are merged later, so the detector
        // can re-arm quickly for fast strumming.
        settings.holdOff = min(0.08, mergeWindow)
        return settings
    }

    // MARK: - Devices

    func refreshDevices() {
        devices = CoreAudioDevices.inputDevices()
        if selectedDeviceUID == nil || !devices.contains(where: { $0.id == selectedDeviceUID }) {
            // Prefer a USB audio interface (often listed as "USB-Audio"), else the default input.
            let usb = devices.first { $0.name.localizedCaseInsensitiveContains("usb") }
            if selectedDeviceUID == nil {
                selectedDeviceUID = usb?.id ?? CoreAudioDevices.defaultInputUID() ?? devices.first?.id
            }
        }
        hasSavedCalibration = selectedDeviceUID.map { defaults.array(forKey: Keys.filter($0)) != nil } ?? false
    }

    private func watchDevices() {
        var address = CoreAudioDevices.address(kAudioHardwarePropertyDevices)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.devicesChanged() }
        }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        deviceListener = listener
    }

    private func devicesChanged() {
        refreshDevices()
        if isListening, let uid = selectedDeviceUID, !devices.contains(where: { $0.id == uid }) {
            stopListening()
            errorMessage = L10n.text("The guitar input was disconnected.")
        }
    }

    // MARK: - Listening

    func toggleListening() {
        isListening ? stopListening() : startListening()
    }

    func startListening(then completion: (@MainActor (Bool) -> Void)? = nil) {
        guard !isListening, !isStarting else {
            completion?(isListening)
            return
        }
        guard let uid = selectedDeviceUID else {
            errorMessage = L10n.text("Choose the audio input your guitar is connected to.")
            completion?(false)
            return
        }
        isStarting = true
        errorMessage = nil
        let wantsMacAudio = ignoreMacAudio
        Task { @MainActor in
            defer { isStarting = false }
            guard await GuitarAudioCapture.requestInputAccess() else {
                errorMessage = GuitarAudioError.microphoneDenied.errorDescription
                completion?(false)
                return
            }
            do {
                let started = try capture.start(deviceUID: uid, captureMacAudio: wantsMacAudio)
                sampleRate = started.sampleRate
                capturesMacAudio = started.capturesMacAudio
                let saved = defaults.array(forKey: Keys.filter(uid)) as? [Float]
                hasSavedCalibration = saved != nil
                processor.start(sampleRate: started.sampleRate, cancelMacAudio: started.capturesMacAudio,
                                savedFilter: saved, settings: plannerSettings, detection: detectionSettings)
                resetLiveState()
                isListening = true
                log(L10n.format("Guitar input started: %@, %d Hz%@.", selectedDeviceName ?? uid, Int(started.sampleRate),
                                started.capturesMacAudio ? L10n.text(", ignoring Mac audio") : ""))
                completion?(true)
            } catch {
                errorMessage = error.localizedDescription
                completion?(false)
            }
        }
    }

    func stopListening() {
        if lightsOn { stopLights(reason: nil) }
        processor.stop()
        capture.stop()
        isListening = false
        isAudioFlowing = false
        cancelStatus = nil
        inputLevel = AudioLevel.silence
        cleanedLevel = AudioLevel.silence
        macLevel = nil
    }

    private func restartListening() {
        let hadLights = lightsOn
        stopListening()
        startListening { [weak self] started in
            if started, hadLights { self?.startLights() }
        }
    }

    private func resetLiveState() {
        history = []
        strums = []
        lastStrum = nil
        strumCount = 0
        audioTime = 0
    }

    // MARK: - Calibration

    func calibrate() {
        guard isListening, capturesMacAudio else { return }
        processor.calibrate(seconds: Self.calibrationSeconds)
        log(L10n.text("Guitar Mode: calibrating Mac audio removal. Keep the strings quiet."))
    }

    func forgetCalibration() {
        guard let uid = selectedDeviceUID else { return }
        defaults.removeObject(forKey: Keys.filter(uid))
        hasSavedCalibration = false
        if isListening { restartListening() }
    }

    private func saveCalibration(_ weights: [Float]) {
        guard let uid = selectedDeviceUID else { return }
        defaults.set(weights, forKey: Keys.filter(uid))
        hasSavedCalibration = true
        log(L10n.text("Guitar Mode: Mac audio removal calibrated and saved."))
    }

    // MARK: - Lights

    func toggleLights() {
        lightsOn ? stopLights(reason: nil) : startLights()
    }

    // MARK: - Shortcut

    /// Whether the saved Fn layer maps G to F18. (The keyboard can't report
    /// its keymap over the receiver, so this is what the app last sent.)
    var isFnGSetUp: Bool {
        app?.keymapProfile[.fn][GuitarShortcut.fnLayerKey] == GuitarShortcut.fnLayerAction
    }

    /// Maps Fn+G to F18 on the keyboard (needs the USB-C cable once). Other
    /// Fn layer changes made in Key Mapping are kept.
    func setUpFnG() {
        guard let app else { return }
        app.setKeymapAction(GuitarShortcut.fnLayerAction, for: GuitarShortcut.fnLayerKey, in: .fn)
        app.applyKeymap(layer: .fn)
    }

    /// From Fn+G or ⌃⌥⌘G, usually with the app in the background: the
    /// keyboard lights are the feedback, and a beep means it couldn't start.
    private func toggleFromShortcut() {
        if lightsOn {
            stopLights(reason: L10n.text("Guitar Mode off (shortcut): lighting and sleep setting restored."))
        } else {
            startLights { started in
                if !started { NSSound.beep() }
            }
        }
    }

    func startLights(then completion: ((Bool) -> Void)? = nil) {
        guard !lightsOn else {
            completion?(true)
            return
        }
        guard let app, app.isDonglePresent else {
            errorMessage = L10n.text("Plug in the 2.4G receiver to light up the keyboard.")
            completion?(false)
            return
        }
        guard isListening else {
            startListening { [weak self] started in
                guard let self, started else {
                    completion?(false)
                    return
                }
                self.startLights(then: completion)
            }
            return
        }
        errorMessage = nil
        // Restore afterwards: the last lighting the app applied and the
        // user's sleep setting (the keyboard can't report either).
        let state = (lighting: app.lightingToRestore,
                     responseLevel: app.keyResponseLevel, sleepTime: app.sleepTime)
        restoreState = state
        sender.resetStats()
        lightStats = GuitarLightSender.Stats()
        // "No Sleep" keeps the backlight on while nobody types (phase 1, L7).
        sender.perform({ device in
            try device.applyPerformance(level: state.responseLevel, sleepTime: 0)
        }, completion: { [weak self] error in
            guard let error else { return }
            Task { @MainActor in self?.log(L10n.format("Guitar Mode: couldn't turn off keyboard sleep: %@.", error.localizedDescription)) }
        })
        processor.update(settings: plannerSettings, detection: detectionSettings)
        processor.setLightsEnabled(true)
        lightsOn = true
        lastStrumDate = Date()
        startAutoOff()
        log(L10n.text("Guitar Mode on: the keyboard lights up when you strum."))
        completion?(true)
    }

    func stopLights(reason: String?) {
        guard lightsOn else { return }
        processor.setLightsEnabled(false)
        lightsOn = false
        autoOffTask?.cancel()
        autoOffTask = nil
        if let state = restoreState {
            sender.perform({ device in
                let lighting = state.lighting
                try device.applyRGB(mode: lighting.mode, brightness: lighting.brightness, speed: lighting.speed,
                                    direction: lighting.direction, colorful: lighting.colorful,
                                    color: (lighting.red << 16) | (lighting.green << 8) | lighting.blue)
                try device.applyPerformance(level: state.responseLevel, sleepTime: state.sleepTime)
            }, completion: { [weak self] error in
                Task { @MainActor in
                    if let error {
                        self?.log(L10n.format("Guitar Mode: couldn't restore the lighting: %@.", error.localizedDescription))
                    }
                }
            })
        }
        restoreState = nil
        sender.disconnect()
        log(reason ?? L10n.text("Guitar Mode off: lighting and sleep setting restored."))
    }

    private func startAutoOff() {
        autoOffTask?.cancel()
        autoOffTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, self.lightsOn else { return }
                if Date().timeIntervalSince(self.lastStrumDate) > Self.autoOffMinutes * 60 {
                    self.stopLights(reason: L10n.format("Guitar Mode turned off after %d minutes without playing.", Int(Self.autoOffMinutes)))
                    return
                }
            }
        }
    }

    /// When the app quits mid-session, put the keyboard back before exiting.
    private func shutDown() {
        guard lightsOn, let state = restoreState else {
            capture.stop()
            return
        }
        processor.setLightsEnabled(false)
        processor.stop()
        capture.stop()
        sender.performAndWait { device in
            let lighting = state.lighting
            try device.applyRGB(mode: lighting.mode, brightness: lighting.brightness, speed: lighting.speed,
                                direction: lighting.direction, colorful: lighting.colorful,
                                color: (lighting.red << 16) | (lighting.green << 8) | lighting.blue)
            try device.applyPerformance(level: state.responseLevel, sleepTime: state.sleepTime)
        }
    }

    // MARK: - Settings

    func resetLearning() {
        processor.resetLearning()
        learnedHardLevel = StrumLightPlanner.defaultHardLevel
    }

    private func pushSettings() {
        processor.update(settings: plannerSettings, detection: detectionSettings)
    }

    private func pushColor() {
        sender.setColor(color.rgb24)
    }

    // MARK: - Updates from the processing queue

    private func apply(_ snapshot: GuitarProcessor.Snapshot) {
        guard isListening else { return }
        inputLevel = snapshot.inputLevel
        cleanedLevel = snapshot.cleanedLevel
        macLevel = snapshot.macLevel
        cancelStatus = snapshot.cancel
        audioTime = snapshot.time
        isAudioFlowing = snapshot.silentFor < 1
        learnedHardLevel = snapshot.hardLevel
        followScale = snapshot.followScale
        history.append(LevelPoint(time: snapshot.time, level: snapshot.cleanedLevel))
        let cutoff = snapshot.time - Self.historySeconds
        if let first = history.firstIndex(where: { $0.time >= cutoff }), first > 0 {
            history.removeFirst(first)
        }
        if let first = strums.firstIndex(where: { $0.time >= cutoff }), first > 0 {
            strums.removeFirst(first)
        } else if strums.last.map({ $0.time < cutoff }) == true {
            strums.removeAll()
        }
    }

    private func apply(_ report: GuitarProcessor.StrumReport) {
        guard isListening else { return }
        let sent = lightsOn && report.brightness != nil
        let mark = StrumMark(time: report.hit.time, loudness: report.hit.loudness, brightness: report.brightness,
                             ignored: report.ignored, sentToKeyboard: sent, date: Date())
        strums.append(mark)
        lastStrum = mark
        if !report.ignored && report.brightness != nil {
            strumCount += 1
            lastStrumDate = Date()
        }
    }

    private func log(_ message: String) {
        app?.log(message)
    }
}
