import AVFoundation
import CoreAudio
import Foundation

/// An audio input the guitar can come from. Interfaces often have generic
/// names such as "USB-Audio", so it is remembered by its unique ID.
struct AudioInputDevice: Identifiable, Hashable, Sendable {
    let id: String // Core Audio device UID
    let name: String
    let channels: Int
}

enum GuitarAudioError: LocalizedError {
    case microphoneDenied
    case deviceNotFound
    case coreAudio(String, OSStatus)
    case unsupportedFormat
    case macAudioNeedsNewerMacOS

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return L10n.text("Audio input access is off. Allow it in System Settings → Privacy & Security → Microphone.")
        case .deviceNotFound:
            return L10n.text("The selected audio input isn't connected.")
        case .coreAudio(let step, let status):
            return L10n.format("%@ failed (OSStatus %d).", step, Int(status))
        case .unsupportedFormat:
            return L10n.text("The audio input uses a format the app can't read.")
        case .macAudioNeedsNewerMacOS:
            return L10n.text("Ignoring Mac audio needs macOS 14.2 or later.")
        }
    }
}

/// Small Core Audio property helpers.
enum CoreAudioDevices {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func allDeviceIDs() -> [AudioDeviceID] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func inputChannels(_ id: AudioDeviceID) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func sampleRate(_ id: AudioObjectID) -> Double {
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        _ = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate)
        return rate
    }

    /// Formats of the device's input streams, in the order the IOProc sees them.
    static func inputStreamFormats(_ id: AudioObjectID) -> [AudioStreamBasicDescription] {
        var addr = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &streams) == noErr else { return [] }
        return streams.map { stream in
            var formatAddr = address(kAudioStreamPropertyVirtualFormat)
            var format = AudioStreamBasicDescription()
            var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            _ = AudioObjectGetPropertyData(stream, &formatAddr, 0, nil, &formatSize, &format)
            return format
        }
    }

    static func inputDevices() -> [AudioInputDevice] {
        allDeviceIDs().compactMap { id in
            let channels = inputChannels(id)
            guard channels > 0, let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            let name = string(id, kAudioObjectPropertyName) ?? uid
            guard !name.hasPrefix(GuitarAudioCapture.aggregateName) else { return nil }
            return AudioInputDevice(id: uid, name: name, channels: channels)
        }
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        allDeviceIDs().first { string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    static func defaultInputUID() -> String? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else { return nil }
        return string(id, kAudioDevicePropertyDeviceUID)
    }
}

/// Records the guitar input and, optionally, the Mac's own audio on the same
/// clock. With Mac audio, a system audio tap and the guitar input are joined
/// in a private aggregate device (the guitar input is the clock), which is
/// what phase 1b used. The audio thread only copies samples into a buffer;
/// the processing queue drains it.
final class GuitarAudioCapture: @unchecked Sendable {
    static let aggregateName = "Aula Guitar Mode"

    struct Started {
        let sampleRate: Double
        let capturesMacAudio: Bool
    }

    private let lock = NSLock()
    private var inputBuffer: [Float] = []
    private var referenceBuffer: [Float] = []
    private var bufferLimit = 0
    private var hasReference = false

    private var runningDevice = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?

    static func requestInputAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start(deviceUID: String, captureMacAudio: Bool) throws -> Started {
        stop()
        guard let deviceID = CoreAudioDevices.deviceID(forUID: deviceUID) else { throw GuitarAudioError.deviceNotFound }

        var device = deviceID
        if captureMacAudio {
            guard #available(macOS 14.2, *) else { throw GuitarAudioError.macAudioNeedsNewerMacOS }
            device = try makeAggregate(guitarUID: deviceUID)
        }

        let formats = CoreAudioDevices.inputStreamFormats(device)
        let isFloat = { (format: AudioStreamBasicDescription) in
            format.mFormatID == kAudioFormatLinearPCM && format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mBitsPerChannel == 32
        }
        guard let first = formats.first, isFloat(first), !captureMacAudio || (formats.count >= 2 && formats.allSatisfy(isFloat)) else {
            destroyAggregate()
            throw GuitarAudioError.unsupportedFormat
        }

        let rate = CoreAudioDevices.sampleRate(device)
        lock.lock()
        bufferLimit = Int(max(rate, 8000) * 2)
        inputBuffer = []
        inputBuffer.reserveCapacity(bufferLimit)
        referenceBuffer = []
        referenceBuffer.reserveCapacity(bufferLimit)
        hasReference = captureMacAudio
        lock.unlock()

        var newProc: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcIDWithBlock(&newProc, device, nil) { [weak self] _, input, _, _, _ in
            self?.receive(input)
        }
        guard status == noErr, let newProc else {
            destroyAggregate()
            throw GuitarAudioError.coreAudio(L10n.text("Opening the audio input"), status)
        }
        status = AudioDeviceStart(device, newProc)
        guard status == noErr else {
            AudioDeviceDestroyIOProcID(device, newProc)
            destroyAggregate()
            throw GuitarAudioError.coreAudio(L10n.text("Starting the audio input"), status)
        }
        procID = newProc
        runningDevice = device
        return Started(sampleRate: rate, capturesMacAudio: captureMacAudio)
    }

    func stop() {
        if let procID {
            AudioDeviceStop(runningDevice, procID)
            AudioDeviceDestroyIOProcID(runningDevice, procID)
        }
        procID = nil
        runningDevice = AudioObjectID(kAudioObjectUnknown)
        destroyAggregate()
    }

    /// Everything recorded since the last call: mono guitar input and, when
    /// capturing Mac audio, the mono Mac audio (same length).
    func drain() -> (input: [Float], reference: [Float]?) {
        lock.lock()
        defer { lock.unlock() }
        let input = inputBuffer
        let reference = hasReference ? referenceBuffer : nil
        inputBuffer.removeAll(keepingCapacity: true)
        referenceBuffer.removeAll(keepingCapacity: true)
        return (input, reference)
    }

    // MARK: - Audio thread

    private func receive(_ list: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let guitar = buffers.first else { return }
        lock.lock()
        defer { lock.unlock() }
        Self.appendMono(guitar, to: &inputBuffer)
        if hasReference {
            if buffers.count >= 2 {
                Self.appendMono(buffers[buffers.count - 1], to: &referenceBuffer)
            }
            // Keep both the same length even if a buffer was short.
            if referenceBuffer.count < inputBuffer.count {
                referenceBuffer.append(contentsOf: repeatElement(0, count: inputBuffer.count - referenceBuffer.count))
            } else if referenceBuffer.count > inputBuffer.count {
                referenceBuffer.removeLast(referenceBuffer.count - inputBuffer.count)
            }
        }
        // If processing stalls, drop the oldest audio rather than grow.
        if inputBuffer.count > bufferLimit {
            let excess = inputBuffer.count - bufferLimit
            inputBuffer.removeFirst(excess)
            if hasReference { referenceBuffer.removeFirst(min(excess, referenceBuffer.count)) }
        }
    }

    @discardableResult
    private static func appendMono(_ buffer: AudioBuffer, to destination: inout [Float]) -> Int {
        guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { return 0 }
        let channels = max(Int(buffer.mNumberChannels), 1)
        let frames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / channels
        let scale = 1 / Float(channels)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channels { sum += data[frame * channels + channel] }
            destination.append(sum * scale)
        }
        return frames
    }

    // MARK: - Mac audio tap

    @available(macOS 14.2, *)
    private func makeAggregate(guitarUID: String) throws -> AudioObjectID {
        // Tap all system audio, unmuted, so the user still hears it.
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        description.name = Self.aggregateName
        var newTap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &newTap)
        guard status == noErr else { throw GuitarAudioError.coreAudio(L10n.text("Capturing Mac audio"), status) }
        tapID = newTap

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: Self.aggregateName,
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: guitarUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // Auto-start would run the device only while the Mac plays
            // something, so the guitar alone gave no audio at all.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: guitarUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]]
        ]
        var newAggregate = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &newAggregate)
        guard status == noErr else {
            destroyAggregate()
            throw GuitarAudioError.coreAudio(L10n.text("Combining the guitar input with Mac audio"), status)
        }
        aggregateID = newAggregate
        // The aggregate needs a moment before its streams are ready (phase 1b).
        Thread.sleep(forTimeInterval: 0.3)
        return newAggregate
    }

    private func destroyAggregate() {
        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            if #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID) }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }
}
