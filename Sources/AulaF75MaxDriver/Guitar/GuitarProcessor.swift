import AulaCore
import Foundation

/// Runs Guitar Mode's audio processing on its own queue: drains the capture
/// every 5 ms, removes Mac audio, finds strums (for the graph and to learn
/// the hard-strum level), sets the keyboard brightness from the guitar's
/// level, and reports meter snapshots ~30 times a second.
final class GuitarProcessor: @unchecked Sendable {
    struct Snapshot: Sendable {
        /// Seconds of audio processed so far.
        var time: Double
        var inputLevel: Float
        var cleanedLevel: Float
        var macLevel: Float?
        var cancel: LoopbackCanceller.Status?
        var hardLevel: Float
        /// Share of full colour Follow shows now (0 = dark).
        var followScale: Double
        /// Seconds since audio last arrived.
        var silentFor: Double
    }

    struct StrumReport: Sendable {
        let hit: StrumHit
        /// Brightness it maps to (nil = merged into the previous strum or too quiet).
        let brightness: Int?
        /// Ignored while calibrating or before the Mac audio delay is found.
        let ignored: Bool
    }

    private let queue = DispatchQueue(label: "aula.guitar.processing", qos: .userInteractive)
    private let capture: GuitarAudioCapture
    private let sender: GuitarLightSender
    private var timer: DispatchSourceTimer?

    // Queue-only state.
    private var sampleRate = 44_100.0
    private var detector = StrumDetector(sampleRate: 44_100)
    private var planner = StrumLightPlanner()
    private var canceller: LoopbackCanceller?
    private var musicGate = ResidualMusicGate()
    private var processedSamples = 0
    private var inputPeak = AudioLevel.silence
    private var cleanedPeak = AudioLevel.silence
    private var macPeak = AudioLevel.silence
    private var lastSnapshot = Date.distantPast
    private var lastAudio = Date()
    private var lastMacAudio = Date.distantPast
    private var lightsEnabled = false
    private var follower: LightFollower = {
        var follower = LightFollower()
        follower.steps = GuitarProcessor.followSteps
        return follower
    }()
    /// Follow dims by colour in this many steps (the keyboard's own
    /// brightness 1–2 look almost off, phase 2 test).
    static let followSteps = 10

    var onSnapshot: (@Sendable (Snapshot) -> Void)?
    var onStrum: (@Sendable (StrumReport) -> Void)?
    var onCalibrated: (@Sendable ([Float]) -> Void)?

    init(capture: GuitarAudioCapture, sender: GuitarLightSender) {
        self.capture = capture
        self.sender = sender
    }

    /// Starts processing a capture that has just started.
    func start(sampleRate: Double, cancelMacAudio: Bool, savedFilter: [Float]?, settings: StrumLightPlanner.Settings,
               detection: StrumDetector.Settings) {
        queue.async { [self] in
            self.sampleRate = sampleRate
            detector = StrumDetector(sampleRate: sampleRate, settings: detection)
            planner = StrumLightPlanner(settings: settings)
            canceller = cancelMacAudio ? LoopbackCanceller(sampleRate: sampleRate, weights: savedFilter) : nil
            canceller?.onCalibrated = { [weak self] weights in self?.onCalibrated?(weights) }
            musicGate.reset()
            processedSamples = 0
            lastAudio = Date()
            _ = capture.drain()

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            canceller = nil
        }
    }

    func setLightsEnabled(_ enabled: Bool) {
        queue.async {
            self.lightsEnabled = enabled
            self.follower.reset()
        }
    }

    func update(settings: StrumLightPlanner.Settings, detection: StrumDetector.Settings) {
        queue.async {
            self.planner.settings = settings
            self.detector.settings = detection
        }
    }

    func resetLearning() {
        queue.async { self.planner.resetLearning() }
    }

    func calibrate(seconds: Double) {
        queue.async { self.canceller?.startCalibration(seconds: seconds) }
    }

    // MARK: - Processing

    private func tick() {
        let (input, reference) = capture.drain()
        let now = Date()
        guard !input.isEmpty else {
            sendSnapshotIfDue(now)
            return
        }
        lastAudio = now
        inputPeak = max(inputPeak, AudioLevel.decibels(input))

        var cleaned = input
        var removedMusic: Float = 0
        if let canceller, let reference {
            let macLevel = AudioLevel.decibels(reference)
            macPeak = max(macPeak, macLevel)
            if macLevel > -70 { lastMacAudio = now }
            cleaned = canceller.process(input: input, reference: reference)
            removedMusic = canceller.lastEstimatePower
        }
        let chunkTime = Double(processedSamples) / sampleRate
        processedSamples += input.count

        for hit in detector.process(cleaned) {
            cleanedPeak = max(cleanedPeak, hit.loudness)
            handle(hit)
        }
        let cleanedLevel = AudioLevel.decibels(cleaned)
        cleanedPeak = max(cleanedPeak, cleanedLevel)
        if !cleaned.isEmpty {
            // Take out what is probably leftover music (sharp drum hits)
            // before the level reaches the lights.
            // (The level before the gate still decides whether the strings
            // stopped: a drum hit the gate took out isn't a stop.)
            var guitarLevel = cleanedLevel
            if canceller != nil {
                let power = cleaned.withUnsafeBufferPointer { AudioLevel.power($0) }
                guitarLevel = AudioLevel.decibels(power: musicGate.guitarPower(cleaned: power, music: removedMusic, at: chunkTime))
            }
            follow(level: guitarLevel, heard: cleanedLevel, samples: cleaned.count)
        }
        sendSnapshotIfDue(now)
    }

    private func handle(_ hit: StrumHit) {
        // While calibrating the strings should be silent, and before the
        // delay is found the Mac audio isn't removed yet: anything heard
        // then may be music.
        var ignored = false
        if let status = canceller?.status {
            let macPlaying = Date().timeIntervalSince(lastMacAudio) < 1
            ignored = status.isCalibrating || (status.delay == nil && macPlaying)
        }
        let brightness = ignored ? nil : planner.handle(hit)
        onStrum?(StrumReport(hit: hit, brightness: brightness, ignored: ignored))
    }

    private func follow(level: Float, heard: Float, samples: Int) {
        // Same rule as for strums: no light while calibrating or while Mac
        // audio plays and isn't being removed yet.
        var blocked = false
        if let status = canceller?.status {
            blocked = status.isCalibrating || (status.delay == nil && Date().timeIntervalSince(lastMacAudio) < 1)
        }
        let duration = Double(samples) / sampleRate
        let change = follower.update(level: blocked ? AudioLevel.silence : level, duration: duration,
                                     at: Double(processedSamples) / sampleRate,
                                     minimumStrength: planner.settings.minimumStrength, hardLevel: planner.hardLevel,
                                     heard: blocked ? AudioLevel.silence : heard)
        if let change, lightsEnabled {
            sender.show(step: change, of: Self.followSteps)
        }
    }

    private func sendSnapshotIfDue(_ now: Date) {
        guard now.timeIntervalSince(lastSnapshot) >= 1.0 / 30 else { return }
        lastSnapshot = now
        let snapshot = Snapshot(
            time: Double(processedSamples) / sampleRate,
            inputLevel: inputPeak,
            cleanedLevel: canceller == nil ? inputPeak : cleanedPeak,
            macLevel: canceller == nil ? nil : macPeak,
            cancel: canceller?.status,
            hardLevel: planner.hardLevel,
            followScale: ColorDimming.scale(step: follower.level, of: Self.followSteps),
            silentFor: now.timeIntervalSince(lastAudio)
        )
        inputPeak = AudioLevel.silence
        cleanedPeak = AudioLevel.silence
        macPeak = AudioLevel.silence
        onSnapshot?(snapshot)
    }
}

/// Sends Guitar Mode's lighting commands to the keyboard over the 2.4 GHz
/// receiver, one at a time. The keyboard stays in Static at brightness 5 and
/// the colour is dimmed instead (finer steps than the keyboard's 5 levels,
/// whose lowest look almost off). If a change arrives while a command is
/// being sent, only the newest waiting one is kept.
final class GuitarLightSender: @unchecked Sendable {
    struct Stats: Equatable, Sendable {
        var sent = 0
        var replaced = 0
        var failed = 0
        var lastError: String?
    }

    private static let staticMode = 1

    private let queue = DispatchQueue(label: "aula.guitar.lights", qos: .userInteractive)
    private let lock = NSLock()
    private var color = 0x00A0FF
    /// Share of full colour waiting to be sent (0 = dark).
    private var waiting: Double?
    private var busy = false
    private var stats = Stats()
    private var device: WirelessAulaDevice?

    var onStats: (@Sendable (Stats) -> Void)?

    func setColor(_ newColor: Int) {
        lock.withLock { color = newColor }
    }

    func resetStats() {
        lock.withLock { stats = Stats() }
    }

    /// Shows `step` of `steps` until told otherwise (0 = dark).
    func show(step: Int, of steps: Int) {
        let scale = ColorDimming.scale(step: step, of: steps)
        let start: Bool = lock.withLock {
            if busy {
                if waiting != nil { stats.replaced += 1 }
                waiting = scale
                return false
            }
            busy = true
            waiting = scale
            return true
        }
        guard start else { return }
        queue.async { [self] in drainWaiting() }
    }

    /// Runs other keyboard work (setup and restore) in order with the light changes.
    func perform(_ work: @escaping @Sendable (WirelessAulaDevice) throws -> Void, completion: (@Sendable (Error?) -> Void)? = nil) {
        queue.async { [self] in completion?(run(work)) }
    }

    /// Like `perform`, but waits for it (used when the app quits).
    func performAndWait(_ work: @escaping @Sendable (WirelessAulaDevice) throws -> Void) {
        queue.sync { [self] in _ = run(work) }
    }

    /// Closes the receiver connection.
    func disconnect() {
        queue.async { [self] in device = nil }
    }

    private func drainWaiting() {
        while true {
            let next: (scale: Double, color: Int)? = lock.withLock {
                guard let scale = waiting else {
                    busy = false
                    return nil
                }
                waiting = nil
                return (scale, color)
            }
            guard let next else { return }
            let shown = ColorDimming.apply(next.scale, to: next.color)
            let error = run { device in
                // No commit report: the LED report alone works (phase 1, L3)
                // and saves a USB message and a 50 ms pause.
                try device.applyRGB(mode: Self.staticMode, brightness: 5, speed: 3,
                                    direction: 0, colorful: false, color: shown, commit: false)
            }
            let snapshot: Stats = lock.withLock {
                if let error {
                    stats.failed += 1
                    stats.lastError = error.localizedDescription
                } else {
                    stats.sent += 1
                }
                return stats
            }
            onStats?(snapshot)
        }
    }

    /// Runs on `queue`. Reconnects once if the receiver connection went stale.
    private func run(_ work: (WirelessAulaDevice) throws -> Void) -> Error? {
        for attempt in 0..<2 {
            do {
                let current = try device ?? WirelessAulaDevice.connect()
                device = current
                try work(current)
                return nil
            } catch {
                device = nil
                if attempt == 1 { return error }
            }
        }
        return nil
    }
}
