import Foundation

/// Loudness helpers shared by the Guitar Mode audio code.
public enum AudioLevel {
    /// Silence floor used for meters and comparisons.
    public static let silence: Float = -120

    public static func decibels(power: Float) -> Float {
        power > 1e-12 ? 10 * log10(power) : silence
    }

    /// Mean power of a block of samples.
    public static func power(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return sum / Float(samples.count)
    }

    public static func decibels(_ samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { decibels(power: power($0)) }
    }
}

/// One detected strum: when it started (seconds since the detector started)
/// and how loud it got in the first moments (dB, 0 = full scale).
public struct StrumHit: Equatable, Sendable {
    public let time: Double
    public let loudness: Float

    public init(time: Double, loudness: Float) {
        self.time = time
        self.loudness = loudness
    }
}

/// Finds strums in a mono guitar signal. A strum is a sudden rise of at least
/// `rise` dB above the quietest level of the last `quietWindow`, above `floor`.
/// Its loudness is the peak block level over the next `measure` seconds, and
/// after a strum the detector ignores new rises for `holdOff`.
///
/// The numbers come from the phase 1 tests: 9 dB rise, 150 ms quiet window and
/// 150 ms hold-off (80 ms counted most strums twice), 60 ms to measure.
public struct StrumDetector: Sendable {
    public struct Settings: Equatable, Sendable {
        public var floor: Float = -50
        public var rise: Float = 9
        public var quietWindow: Double = 0.15
        public var holdOff: Double = 0.15
        public var measure: Double = 0.06
        public var blockSize = 512

        public init() {}
    }

    public let sampleRate: Double
    public var settings: Settings

    /// Level of the most recent complete block, for meters.
    public private(set) var lastBlockLevel: Float = AudioLevel.silence

    private var partial: [Float] = []
    private var blocksDone = 0
    private var history: [(time: Double, level: Float)] = []
    private var lastStart = -Double.infinity
    private var measuring: (start: Double, loudness: Float)?

    public init(sampleRate: Double, settings: Settings = Settings()) {
        self.sampleRate = sampleRate
        self.settings = settings
        partial.reserveCapacity(settings.blockSize)
    }

    /// Feeds samples in any chunk size; returns the strums completed by them.
    public mutating func process(_ samples: UnsafeBufferPointer<Float>) -> [StrumHit] {
        var hits: [StrumHit] = []
        let blockSize = max(settings.blockSize, 1)
        var index = 0
        while index < samples.count {
            let take = min(blockSize - partial.count, samples.count - index)
            partial.append(contentsOf: UnsafeBufferPointer(rebasing: samples[index..<(index + take)]))
            index += take
            if partial.count == blockSize {
                let level = partial.withUnsafeBufferPointer { AudioLevel.decibels(power: AudioLevel.power($0)) }
                if let hit = handleBlock(level: level) { hits.append(hit) }
                partial.removeAll(keepingCapacity: true)
            }
        }
        return hits
    }

    public mutating func process(_ samples: [Float]) -> [StrumHit] {
        samples.withUnsafeBufferPointer { process($0) }
    }

    private mutating func handleBlock(level: Float) -> StrumHit? {
        let time = Double(blocksDone * settings.blockSize) / sampleRate
        blocksDone += 1
        lastBlockLevel = level

        history.append((time, level))
        while let first = history.first, time - first.time > settings.quietWindow {
            history.removeFirst()
        }
        // The rise counts against levels heard since the hold-off ended, so a
        // strum that is still building doesn't trigger again from the quiet
        // before it.
        let rearmed = lastStart + settings.holdOff
        let quiet = history.lazy.filter { $0.time >= rearmed }.map(\.level).min() ?? level

        if measuring == nil, level > settings.floor, level - quiet >= settings.rise, time >= rearmed {
            measuring = (time, level)
            lastStart = time
        }
        guard var current = measuring else { return nil }
        current.loudness = max(current.loudness, level)
        measuring = current
        guard time - current.start >= settings.measure else { return nil }
        measuring = nil
        return StrumHit(time: current.start, loudness: current.loudness)
    }
}
