import Foundation

/// Turns strums into keyboard light commands (brightness 1–5), live.
///
/// Every lighting command is saved to the keyboard's memory, so the planner
/// sends as few as possible. One strum often arrives as a short cluster of
/// hits (pick scrape, then the chord), so hits closer than `mergeWindow` to
/// the previous hit belong to the same strum: the first hit lights up at
/// once, and a later hit in the cluster is only sent if it is brighter.
///
/// Brightness runs from `minimumStrength` (1) to the "hard strum" level (5).
/// That level is either fixed or, by default, learned from the player's own
/// recent strums, since clean and distorted patches peak at different levels.
public struct StrumLightPlanner: Sendable {
    public struct Settings: Equatable, Sendable {
        /// Quieter hits are ignored (leftover music stays below this).
        public var minimumStrength: Float = -45
        /// Loudness that maps to brightness 5; nil learns it from playing.
        public var hardStrumLevel: Float? = nil
        public var mergeWindow: Double = 0.3

        public init() {}
    }

    /// Hard-strum level used until enough strums are heard.
    public static let defaultHardLevel: Float = -20
    /// The hard level always stays at least this far above the minimum.
    public static let minimumSpan: Float = 10
    static let learnedStrums = 24
    static let strumsBeforeLearning = 5

    public var settings: Settings
    private var recent: [Float] = []
    private var event: (start: Double, brightness: Int)?

    public init(settings: Settings = Settings()) {
        self.settings = settings
    }

    /// The loudness that currently maps to brightness 5.
    public var hardLevel: Float {
        let floor = settings.minimumStrength + Self.minimumSpan
        if let fixed = settings.hardStrumLevel { return max(fixed, floor) }
        guard recent.count >= Self.strumsBeforeLearning else { return max(Self.defaultHardLevel, floor) }
        // 80th percentile: robust to one freak peak, and most real strums
        // still land below full brightness.
        let sorted = recent.sorted()
        let index = min(sorted.count - 1, Int((Double(sorted.count - 1) * 0.8).rounded()))
        return max(sorted[index], floor)
    }

    public func brightness(for loudness: Float) -> Int {
        let soft = settings.minimumStrength
        let fraction = (loudness - soft) / (hardLevel - soft)
        return min(5, max(1, 1 + Int((fraction * 4).rounded())))
    }

    /// Returns the brightness to send for this hit, or nil to send nothing.
    public mutating func handle(_ hit: StrumHit) -> Int? {
        guard hit.loudness >= settings.minimumStrength else { return nil }
        let level = brightness(for: hit.loudness)
        defer {
            recent.append(hit.loudness)
            if recent.count > Self.learnedStrums { recent.removeFirst(recent.count - Self.learnedStrums) }
        }
        // Measured from the strum's first hit, so continuous strumming can't
        // chain every hit into one endless strum.
        if var current = event, hit.time - current.start < settings.mergeWindow {
            defer { event = current }
            guard level > current.brightness else { return nil }
            current.brightness = level
            return level
        }
        event = (hit.time, level)
        return level
    }

    /// Forgets the learned range (for example after switching patches).
    public mutating func resetLearning() {
        recent.removeAll()
        event = nil
    }
}

/// "Follow" lighting: the keyboard's brightness follows the guitar's level,
/// so a chord stays lit while it rings and steps down as it fades, going dark
/// below the minimum strength.
///
/// Every change is a keyboard write, so the level only changes when the sound
/// clearly crosses a step (hysteresis), quick dips inside a chord are held
/// over by a slow release, and steps down are at least `minimumInterval`
/// apart. Steps up are never delayed, so a strum lights up at once.
///
/// A stop is the exception: when the sound falls `stopDrop` dB or more below
/// its level just before, to near the minimum strength, and stays there for
/// `stopHold`, the strings were muted, so the lights go dark in one change.
/// A ringing chord fades far slower than that and keeps its slow release; the
/// quick fall from a strum's attack to its ringing stays above the minimum. The hold
/// rides over short dips such as pick attacks. Stops are judged on `heard`,
/// the level before leftover music was taken out: the most the guitar can
/// be. So a drum hit removed by the music gate never looks like a stop, but
/// strings muted over a drum track still do.
public struct LightFollower: Sendable {
    /// How fast the held level may fall, dB per second.
    public var releasePerSecond: Float = 30
    /// Extra margin, in brightness steps, before changing level.
    public var hysteresis: Float = 0.5
    /// Minimum time between steps down. Steps up (a new strum) go at once.
    public var minimumInterval: Double = 0.12
    /// Number of lit steps (1…steps). 5 matches the keyboard's brightness
    /// levels; more steps need dimming by colour.
    public var steps = 5
    /// A fall of at least this many dB below the level just before counts as
    /// a stop. (Tuned on replays: muted strings over a drum track went dark
    /// in 65–150 ms instead of fading for seconds; ringing chords kept fading.)
    public var stopDrop: Float = 15
    /// How long the sound must stay down to count as a stop, seconds.
    public var stopHold: Double = 0.06
    /// How far back "the level just before" looks, seconds.
    public var stopLookBack: Double = 0.15
    /// A stop must end at most this many dB above the minimum strength.
    public var stopFloorMargin: Float = 3

    /// Step shown now: 0 = dark, 1…`steps` = lit.
    public private(set) var level = 0
    public private(set) var envelope = AudioLevel.silence
    /// Stops seen so far (for diagnostics).
    public private(set) var stopCount = 0
    private var lastChange = -Double.infinity
    private var recent: [(time: Double, level: Float)] = []

    public init() {}

    /// Feeds the level of the latest audio (dB) lasting `duration` seconds,
    /// ending at `time`. Returns the new brightness when it changes.
    /// `heard`: the level before leftover music was removed (defaults to `level`).
    public mutating func update(level input: Float, duration: Double, at time: Double,
                                minimumStrength: Float, hardLevel: Float, heard: Float? = nil) -> Int? {
        envelope = max(input, envelope - releasePerSecond * Float(duration))
        let stopped = detectStop(heard: max(heard ?? input, input), at: time,
                                 floor: minimumStrength + stopFloorMargin)
        let target = desiredLevel(minimumStrength: minimumStrength, hardLevel: hardLevel)
        guard target != level, target > level || stopped || time - lastChange >= minimumInterval else { return nil }
        level = target
        lastChange = time
        return target
    }

    public mutating func reset() {
        level = 0
        envelope = AudioLevel.silence
        lastChange = -Double.infinity
        recent.removeAll()
    }

    /// True when the strings were just stopped; the envelope then drops to
    /// the level heard since.
    private mutating func detectStop(heard: Float, at time: Double, floor: Float) -> Bool {
        recent.append((time, heard))
        let holdStart = time - stopHold
        while let first = recent.first, first.time < holdStart - stopLookBack {
            recent.removeFirst()
        }
        guard level > 0 else { return false }
        let before = recent.lazy.filter { $0.time <= holdStart }.map(\.level).max()
        let since = recent.lazy.filter { $0.time > holdStart }.map(\.level).max()
        guard let before, let since, since <= before - stopDrop, since <= floor,
              envelope > since + stopDrop / 2 else { return false }
        envelope = min(envelope, since)
        stopCount += 1
        return true
    }

    private func desiredLevel(minimumStrength: Float, hardLevel: Float) -> Int {
        let span = max(hardLevel - minimumStrength, 1)
        let top = max(steps, 1)
        // Continuous position: 1 at the minimum strength, `top` at the hard level.
        let position = 1 + (envelope - minimumStrength) / span * Float(top - 1)
        if level == 0 {
            return position >= 1 ? min(top, max(1, Int(position.rounded()))) : 0
        }
        if position < 1 - hysteresis { return 0 }
        let current = Float(level)
        if position >= current + 0.5 + hysteresis || position < current - 0.5 - hysteresis {
            return min(top, max(1, Int(position.rounded())))
        }
        return level
    }
}

/// Dimming by colour: the keyboard stays at brightness 5 and the colour is
/// scaled, which gives finer steps than the keyboard's 5 brightness levels,
/// whose lowest levels look almost off. The lowest step stays visible.
public enum ColorDimming {
    /// Share of full colour for `step` of `steps` (0 = off).
    public static func scale(step: Int, of steps: Int, floor: Double = 0.12, gamma: Double = 1.8) -> Double {
        guard step > 0, steps > 0 else { return 0 }
        guard steps > 1 else { return 1 }
        let fraction = Double(min(step, steps) - 1) / Double(steps - 1)
        // Perceived brightness is roughly a power curve of LED output.
        return floor + (1 - floor) * pow(fraction, gamma)
    }

    /// 0xRRGGBB scaled by `scale`.
    public static func apply(_ scale: Double, to color: Int) -> Int {
        let s = min(max(scale, 0), 1)
        let red = Int((Double((color >> 16) & 0xff) * s).rounded())
        let green = Int((Double((color >> 8) & 0xff) * s).rounded())
        let blue = Int((Double(color & 0xff) * s).rounded())
        return (red << 16) | (green << 8) | blue
    }
}
