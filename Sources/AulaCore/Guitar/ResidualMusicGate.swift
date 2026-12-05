import Foundation

/// Last stage after the loopback canceller: removes the part of the cleaned
/// level that is probably leftover Mac audio, before it reaches the lights.
///
/// The canceller knows how loud the music copy in the input should be right
/// now. How much of it gets through (the leak) changes: almost nothing while
/// the delay is tracked, most of it when the guitar hides the delay changes.
/// The gate takes the leak as the smallest cleaned-to-music ratio among the
/// recent loud music moments (one where the guitar is quiet shows the leak
/// alone) and subtracts that much music, with a margin. A sharp drum hit that slips
/// through is then subtracted out; guitar clearly above it still shows.
public struct ResidualMusicGate: Sendable {
    /// How far back the leak estimate looks, seconds.
    public var window: Double = 0.75
    /// Music is subtracted this many times over (8 = 9 dB margin: the
    /// loudest hits leak more than the ones before them; drum-track tests).
    public var margin: Float = 8
    /// Quieter music than this (power) says nothing about the leak (−70 dB).
    public var minimumMusic: Float = 1e-7

    /// Current share of the music that gets through (power ratio).
    public private(set) var leak: Float = 0
    /// Only chunks within this power ratio of the loudest recent music count
    /// (0.1 = 10 dB): drum hits leak more than the quiet parts between them.
    public var loudShare: Float = 0.1
    private var ratios: [(time: Double, ratio: Float, music: Float)] = []

    public init() {}

    /// Guitar power for a chunk, from its cleaned power and the music power
    /// the canceller removed from it.
    public mutating func guitarPower(cleaned: Float, music: Float, at time: Double) -> Float {
        if music > minimumMusic {
            ratios.append((time, min(cleaned / music, 10), music))
        }
        while let first = ratios.first, time - first.time > window {
            ratios.removeFirst()
        }
        let loudest = ratios.lazy.map(\.music).max() ?? 0
        let threshold = loudest * loudShare
        leak = ratios.lazy.filter { $0.music >= threshold }.map(\.ratio).min() ?? 0
        return max(cleaned - margin * leak * music, 0)
    }

    public mutating func reset() {
        ratios.removeAll()
        leak = 0
    }
}
