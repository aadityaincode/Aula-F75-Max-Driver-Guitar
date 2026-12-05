import Foundation
import Testing
@testable import AulaCore

/// Deterministic noise so the tests don't depend on the run.
private struct SeededNoise {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(Int64(bitPattern: state >> 11) % 2_000_001 - 1_000_000) / 1_000_000
    }
}

private func sine(frequency: Double, amplitude: Float, seconds: Double, rate: Double) -> [Float] {
    (0..<Int(seconds * rate)).map { amplitude * Float(sin(2 * Double.pi * frequency * Double($0) / rate)) }
}

private func silence(seconds: Double, rate: Double) -> [Float] {
    [Float](repeating: 0, count: Int(seconds * rate))
}

/// A plucked-string stand-in: a tone that dies away exponentially.
private func pluck(amplitude: Float, seconds: Double, rate: Double, decay: Double = 6) -> [Float] {
    (0..<Int(seconds * rate)).map { n in
        let t = Double(n) / rate
        return amplitude * Float(exp(-decay * t) * sin(2 * Double.pi * 196 * t))
    }
}

struct StrumDetectorTests {
    private let rate = 44_100.0

    @Test func silenceHasNoStrums() {
        var detector = StrumDetector(sampleRate: rate)
        #expect(detector.process(silence(seconds: 2, rate: rate)).isEmpty)
    }

    @Test func oneStrumIsFoundWithItsLoudness() {
        var detector = StrumDetector(sampleRate: rate)
        let signal = silence(seconds: 0.5, rate: rate) + sine(frequency: 196, amplitude: 0.1, seconds: 0.4, rate: rate)
        let hits = detector.process(signal)
        #expect(hits.count == 1)
        #expect(abs(Double(hits[0].time) - Double(0.5)) <= 0.02)
        // A sine of amplitude 0.1 has an RMS level of about −23 dB.
        #expect(abs(Double(hits[0].loudness) - Double(-23)) <= 1)
    }

    @Test func closeRisesCountOnce() {
        var detector = StrumDetector(sampleRate: rate)
        // Two attacks 80 ms apart, like strings of one strum sounding in turn.
        let signal = silence(seconds: 0.5, rate: rate)
            + sine(frequency: 196, amplitude: 0.01, seconds: 0.08, rate: rate)
            + sine(frequency: 196, amplitude: 0.2, seconds: 0.4, rate: rate)
        #expect(detector.process(signal).count == 1)
    }

    @Test func separateStrumsAreCounted() {
        var detector = StrumDetector(sampleRate: rate)
        var signal = silence(seconds: 0.3, rate: rate)
        for _ in 0..<4 {
            signal += pluck(amplitude: 0.2, seconds: 0.5, rate: rate, decay: 12)
        }
        #expect(detector.process(signal).count == 4)
    }

    @Test func quietSoundsBelowTheFloorAreIgnored() {
        var detector = StrumDetector(sampleRate: rate)
        let signal = silence(seconds: 0.5, rate: rate) + sine(frequency: 196, amplitude: 0.002, seconds: 0.4, rate: rate)
        #expect(detector.process(signal).isEmpty) // ≈ −57 dB
    }

    @Test func chunkSizeDoesNotChangeTheResult() {
        var signal = silence(seconds: 0.3, rate: rate)
        for amplitude: Float in [0.05, 0.3, 0.1] {
            signal += pluck(amplitude: amplitude, seconds: 0.6, rate: rate, decay: 10)
        }
        var whole = StrumDetector(sampleRate: rate)
        let expected = whole.process(signal)

        var chunked = StrumDetector(sampleRate: rate)
        var hits: [StrumHit] = []
        var index = 0
        while index < signal.count {
            let end = min(index + 37, signal.count)
            hits += chunked.process(Array(signal[index..<end]))
            index = end
        }
        #expect(hits == expected)
        #expect(hits.count == 3)
    }
}

struct StrumLightPlannerTests {
    @Test func hitsBelowTheMinimumSendNothing() {
        var planner = StrumLightPlanner()
        #expect(planner.handle(StrumHit(time: 1, loudness: -50)) == nil)
    }

    @Test func brightnessSpansTheDefaultRange() {
        let planner = StrumLightPlanner()
        #expect(planner.brightness(for: -45) == 1)
        #expect(planner.brightness(for: -32.5) == 3)
        #expect(planner.brightness(for: -20) == 5)
        #expect(planner.brightness(for: -3) == 5)
    }

    @Test func clusterSendsFirstHitThenOnlyBrighterOnes() {
        var planner = StrumLightPlanner()
        #expect(planner.handle(StrumHit(time: 10.00, loudness: -35)) == 3) // pick scrape: light at once
        #expect(planner.handle(StrumHit(time: 10.15, loudness: -38)) == nil)      // quieter: skip
        #expect(planner.handle(StrumHit(time: 10.30, loudness: -20)) == 5) // the chord: brighter
        #expect(planner.handle(StrumHit(time: 10.25, loudness: -22)) == nil)      // still the same cluster
        #expect(planner.handle(StrumHit(time: 11.20, loudness: -35)) == 3) // a new strum
    }

    @Test func continuousHitsDoNotChainIntoOneStrum() {
        var settings = StrumLightPlanner.Settings()
        settings.mergeWindow = 0.35
        settings.hardStrumLevel = -20
        var planner = StrumLightPlanner(settings: settings)
        var sent: [Int] = []
        // A hit every 100 ms at the same strength for 2 s (window 350 ms).
        for index in 0..<20 {
            if let brightness = planner.handle(StrumHit(time: Double(index) * 0.1, loudness: -30)) {
                sent.append(brightness)
            }
        }
        #expect(sent.count == 5) // 0.0, 0.4, 0.8, 1.2, 1.6 s (each starts a new strum)
    }

    @Test func learnsTheHardStrumLevelFromPlaying() {
        var planner = StrumLightPlanner()
        for index in 0..<12 {
            _ = planner.handle(StrumHit(time: Double(index), loudness: index.isMultiple(of: 2) ? -12 : -18))
        }
        #expect(abs(Double(planner.hardLevel) - Double(-12)) <= 0.01)
        #expect(planner.brightness(for: -12) == 5)
        #expect(planner.brightness(for: -20) == 4)
        #expect(planner.brightness(for: -30) == 3)
    }

    @Test func fixedHardLevelStaysAboveTheMinimum() {
        var settings = StrumLightPlanner.Settings()
        settings.hardStrumLevel = -44
        let planner = StrumLightPlanner(settings: settings)
        #expect(planner.hardLevel == -35)
    }
}

struct LoopbackCancellerTests {
    private let rate = 8_000.0

    /// Smoothed noise standing in for music (smooth enough to interpolate).
    private func music(seconds: Double, seed: UInt64) -> [Float] {
        var noise = SeededNoise(seed: seed)
        let raw = (0..<Int(seconds * rate)).map { _ in noise.next() * 0.3 }
        return raw.indices.map { n in
            (0..<4).reduce(Float(0)) { sum, k in sum + (n >= k ? raw[n - k] : 0) } / 4
        }
    }

    /// The loopback copy: gain × music delayed by a drifting, fractional delay.
    private func loopback(of music: [Float], gain: Float, delay: (Int) -> Double) -> [Float] {
        music.indices.map { n in
            let position = Double(n) - delay(n)
            let base = Int(position.rounded(.down))
            guard base >= 0, base + 1 < music.count else { return 0 }
            let fraction = Float(position - Double(base))
            return gain * (music[base] * (1 - fraction) + music[base + 1] * fraction)
        }
    }

    private func run(_ canceller: LoopbackCanceller, input: [Float], reference: [Float], chunk: Int = 256) -> [Float] {
        var output: [Float] = []
        var index = 0
        while index < input.count {
            let end = min(index + chunk, input.count)
            output += canceller.process(input: Array(input[index..<end]), reference: Array(reference[index..<end]))
            index = end
        }
        return output
    }

    private func level(_ s: [Float], _ range: Range<Int>) -> Float {
        AudioLevel.decibels(Array(s[range]))
    }

    @Test func passesInputThroughWhileTheMacIsSilent() {
        let canceller = LoopbackCanceller(sampleRate: rate)
        let input = sine(frequency: 196, amplitude: 0.1, seconds: 2, rate: rate)
        let output = run(canceller, input: input, reference: silence(seconds: 2, rate: rate))
        #expect(output == input)
        #expect(canceller.status.delay == nil)
    }

    @Test func removesDriftingMusicAfterCalibration() {
        let seconds = 8.0
        let reference = music(seconds: seconds, seed: 7)
        // Delay drifts from 40 to ~62 samples (≈ 2.8 samples/s at 8 kHz).
        let input = loopback(of: reference, gain: 0.18) { 40 + Double($0) * 2.8 / self.rate }

        let canceller = LoopbackCanceller(sampleRate: rate)
        canceller.startCalibration(seconds: 3)
        var calibrated: [Float]?
        canceller.onCalibrated = { calibrated = $0 }
        let output = run(canceller, input: input, reference: reference)

        #expect(calibrated != nil)
        #expect(canceller.status.isCalibrated)
        let last = (output.count - Int(2 * rate))..<output.count
        let removed = level(input, last) - level(output, last)
        #expect(removed > 25, "music only reduced by \(removed) dB")
        #expect(abs(Double(canceller.status.delay ?? 0) - Double(40 + Double(output.count) * 2.8 / rate)) <= 3)
        #expect(canceller.status.latency < 64)
    }

    @Test func keepsTheGuitarWhileItPlays() {
        let seconds = 8.0
        let reference = music(seconds: seconds, seed: 11)
        let echo = loopback(of: reference, gain: 0.18) { 30 + Double($0) * 2 / self.rate }
        // Guitar plays from 4 s on, at about the loopback level.
        var guitar = silence(seconds: 4, rate: rate)
        while guitar.count < echo.count {
            guitar += pluck(amplitude: 0.1, seconds: 0.5, rate: rate)
        }
        guitar = Array(guitar.prefix(echo.count))
        let input = zip(echo, guitar).map { $0 + $1 }

        let canceller = LoopbackCanceller(sampleRate: rate)
        canceller.startCalibration(seconds: 3)
        let output = run(canceller, input: input, reference: reference)

        let playing = Int(5 * rate)..<output.count
        let guitarLevel = level(guitar, playing)
        let leftover = zip(output[playing], guitar[playing]).map { $0 - $1 }
        let leftoverLevel = AudioLevel.decibels(leftover)
        // Whatever isn't guitar (leftover music + damage to the guitar) stays well below it.
        // (A pure tone is the worst case for the slow learning; real playing loses ~1 dB.)
        #expect(guitarLevel - leftoverLevel > 12, "guitar \(guitarLevel) dB, leftover \(leftoverLevel) dB")
    }

    @Test func handlesMusicArrivingBeforeTheMacAudio() {
        // A negative delay: the loopback copy is ahead of the tapped Mac audio.
        let reference = music(seconds: 6, seed: 3)
        let input = loopback(of: reference, gain: 0.2) { _ in -20.4 }
        let canceller = LoopbackCanceller(sampleRate: rate)
        canceller.startCalibration(seconds: 3)
        let output = run(canceller, input: input, reference: reference)

        let delay = canceller.status.delay ?? 0
        #expect(abs(delay + 20.4) <= 1)
        #expect(canceller.status.latency > 20)
        // Outputs trail the input by the latency; compare the last full second.
        let end = output.count
        let removed = level(input, (end - Int(rate))..<end) - level(output, (end - Int(rate))..<end)
        #expect(removed > 25, "music only reduced by \(removed) dB")
    }

    @Test func followsADriftThatReverses() {
        // Rises then falls, scaled from the live take (+5 then −13 samples/s at
        // 44.1 kHz ≈ +1 then −2.4 samples/s at this test's 8 kHz).
        let reference = music(seconds: 9, seed: 21)
        let turn = 4 * rate
        let input = loopback(of: reference, gain: 0.25) { n in
            let t = Double(n)
            return t < turn ? 40 + t * 1 / self.rate : 44 - (t - turn) * 2.4 / self.rate
        }
        let canceller = LoopbackCanceller(sampleRate: rate)
        canceller.startCalibration(seconds: 2)
        let output = run(canceller, input: input, reference: reference)
        let end = output.count
        // Within a couple of seconds after the turn the music is removed again.
        let removed = level(input, (end - Int(2 * rate))..<end) - level(output, (end - Int(2 * rate))..<end)
        #expect(removed > 25, "music only reduced by \(removed) dB")
    }

    @Test func recoversFromASuddenDelayJump() {
        let reference = music(seconds: 10, seed: 5)
        let input = loopback(of: reference, gain: 0.25) { $0 < Int(4 * self.rate) ? 40 : 90 }
        let canceller = LoopbackCanceller(sampleRate: rate)
        canceller.startCalibration(seconds: 2)
        let output = run(canceller, input: input, reference: reference)
        let end = output.count
        #expect(abs((canceller.status.delay ?? 0) - 90) <= 1.5)
        let removed = level(input, (end - Int(2 * rate))..<end) - level(output, (end - Int(2 * rate))..<end)
        #expect(removed > 25, "music only reduced by \(removed) dB")
    }

    @Test func findsTheDelayAgainAfterALongPause() {
        // Music with drift, a minute of silence (backing track paused) in
        // which the real delay wanders off the old drift line, then music again.
        let before = music(seconds: 4, seed: 9)
        let beforeInput = loopback(of: before, gain: 0.25) { 40 + Double($0) * 2 / self.rate }
        let pause = silence(seconds: 60, rate: rate)
        let after = music(seconds: 5, seed: 13)
        let afterInput = loopback(of: after, gain: 0.25) { _ in 20 }

        let canceller = LoopbackCanceller(sampleRate: rate)
        canceller.startCalibration(seconds: 2)
        let output = run(canceller, input: beforeInput + pause + afterInput, reference: before + pause + after)
        let end = output.count
        #expect(abs((canceller.status.delay ?? 0) - 20) <= 1.5, "delay \(String(describing: canceller.status.delay))")
        let input = beforeInput + pause + afterInput
        let removed = level(input, (end - Int(2 * rate))..<end) - level(output, (end - Int(2 * rate))..<end)
        #expect(removed > 25, "music only reduced by \(removed) dB")
    }

    @Test func savedFilterCountsAsCalibrated() {
        let weights = [Float](repeating: 0.01, count: LoopbackCanceller.taps)
        let canceller = LoopbackCanceller(sampleRate: rate, weights: weights)
        #expect(canceller.status.isCalibrated)
        #expect(canceller.weights == weights)
    }
}

struct LightFollowerTests {
    private func run(_ follower: inout LightFollower, levels: [Float], step: Double = 0.01) -> [Int] {
        var changes: [Int] = []
        for (index, level) in levels.enumerated() {
            if let change = follower.update(level: level, duration: step, at: Double(index) * step,
                                            minimumStrength: -45, hardLevel: -20) {
                changes.append(change)
            }
        }
        return changes
    }

    @Test func chordLightsUpThenStepsDownAsItFades() {
        var follower = LightFollower()
        // Silence, then a hard chord fading by 10 dB/s from −20 to −50 dB.
        let levels: [Float] = Array(repeating: -90, count: 20) + (0..<300).map { -20 - Float($0) * 0.1 }
        let changes = run(&follower, levels: levels)
        #expect(changes == [5, 4, 3, 2, 1, 0])
    }

    @Test func quickDipsInsideAChordDontFlicker() {
        var follower = LightFollower()
        // A steady −25 dB chord with 30 ms dips of 8 dB every 100 ms.
        let levels: [Float] = (0..<200).map { $0 % 10 >= 7 ? -33 : -25 }
        #expect(run(&follower, levels: levels).count == 1)
    }

    @Test func staysDarkBelowTheMinimum() {
        var follower = LightFollower()
        #expect(run(&follower, levels: Array(repeating: -50, count: 100)).isEmpty)
    }
}

struct ColorDimmingTests {
    @Test func lowestStepStaysVisibleAndTopIsFull() {
        #expect(ColorDimming.scale(step: 0, of: 10) == 0)
        #expect(abs(ColorDimming.scale(step: 1, of: 10) - 0.12) < 1e-9)
        #expect(ColorDimming.scale(step: 10, of: 10) == 1)
        let scales = (1...10).map { ColorDimming.scale(step: $0, of: 10) }
        #expect(scales == scales.sorted())
    }

    @Test func scalesEachChannel() {
        #expect(ColorDimming.apply(0.5, to: 0xFF8000) == 0x804000)
        #expect(ColorDimming.apply(0, to: 0xFFFFFF) == 0)
    }

    @Test func followerUsesMoreStepsForSmoothFades() {
        var follower = LightFollower()
        follower.steps = 10
        var changes: [Int] = []
        let levels: [Float] = Array(repeating: -90, count: 20) + (0..<300).map { -20 - Float($0) * 0.1 }
        for (index, level) in levels.enumerated() {
            if let change = follower.update(level: level, duration: 0.01, at: Double(index) * 0.01,
                                            minimumStrength: -45, hardLevel: -20) {
                changes.append(change)
            }
        }
        #expect(changes == [10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0])
    }
}
