import Foundation

/// Removes the Mac's own audio from a guitar input that also carries it
/// (an audio interface with "loopback" on), in real time.
///
/// Inputs, sample-aligned on one clock: `input` = guitar + a delayed, quieter
/// copy of the Mac audio, and `reference` = the Mac audio itself (from a
/// system audio tap). Phase 1b found the copy is clean and linear, but its
/// delay drifts by ~13 samples/s because the interface runs on its own clock.
/// So the canceller:
///
/// 1. measures the delay every half second by cross-correlation, plus quick
///    46 ms measurements in between when they are clear, and follows it with
///    a line (delay + drift rate) fitted through the recent measurements;
/// 2. re-samples the reference at that fractional delay (windowed sinc);
/// 3. subtracts it with a short NLMS filter that learns fast during
///    calibration (guitar silent), then only slowly while the guitar plays,
///    except when the cleaned signal is quiet (guitar resting), and only as
///    far as the leftover is likely music; it falls back to the calibrated
///    filter if the output ever gets much louder than the input.
///
/// Fast learning while the guitar plays damages the guitar ("double-talk"),
/// which is why calibration exists. Not thread-safe: use it from one queue.
public final class LoopbackCanceller {
    public struct Status: Equatable, Sendable {
        /// Delay of the Mac audio in the input, in samples, once found.
        public var delay: Double?
        /// Drift of that delay, samples per second.
        public var drift: Double
        /// Seconds since the delay was last confirmed by a measurement.
        public var secondsSinceMeasured: Double?
        public var isCalibrating: Bool
        /// 0…1 while calibrating.
        public var calibrationProgress: Double
        public var isCalibrated: Bool
        /// Extra delay the canceller adds to the output, in samples.
        public var latency: Int
    }

    public static let taps = 32
    public static let lead = 8
    static let sincHalf = 16
    static let fractionSteps = 128

    public let sampleRate: Double
    public var playingRate: Float = 0.02
    public var fastRate: Float = 0.8
    /// Below this cleaned level the guitar is resting, so learn fast.
    public var quietLevel: Float = -45
    /// Minimum correlation for a delay measurement to count.
    public var minimumMatch: Float = 0.4
    /// A measurement this clear is trusted even when it disagrees with the drift line.
    public var strongMatch: Float = 0.75
    /// Minimum correlation for a quick (46 ms) measurement to count.
    public var fineMatch: Float = 0.9

    public private(set) var weights: [Float]
    /// Mean power of the music the filter removed in the last `process` call
    /// (what the loopback copy is predicted to be), for the residual gate.
    public private(set) var lastEstimatePower: Float = 0
    private var estimateSum: Float = 0
    public private(set) var isCalibrated = false
    /// Called on the processing queue when calibration finishes.
    public var onCalibrated: (([Float]) -> Void)?

    // Signal history, addressed by absolute sample index.
    private var input: [Float] = []
    private var reference: [Float] = []
    private var historyStart = 0
    private var aligned: [Float] = []
    private var alignedStart = 0
    private var nextOutput = 0

    // Delay tracker.
    private var anchorIndex = 0
    private var anchorDelay: Double?
    private var drift = 0.0 // samples per sample
    private var lastMeasured: Int?
    private var lastMeasurementAt = 0
    private var measurements: [(index: Int, delay: Double)] = []
    private var lastWideCheck = 0
    /// Last measurement window in which the Mac was playing.
    private var lastMacAudio: Int?
    private var offLineCount = 0
    private var offLineSide = 0
    private let hop: Int
    private let window: Int
    /// Quick measurements between the half-second ones: short windows, close
    /// to the predicted delay, kept only when very clear. They let the line
    /// follow a drift that turns around within a second (drum tracks showed
    /// the slow measurements alone leave sharp hits uncancelled then).
    private let fineHop: Int
    private let fineWindow: Int
    private var lastFineAt = 0

    // NLMS.
    private var smoothedError: Float = 1
    private let attack: Float
    private let release: Float
    private var calibrationLeft = 0
    private var calibrationLength = 0
    /// Short-term power of the filter's music estimate, the cleaned output
    /// and the raw input (~20 ms).
    private var estimatePower: Float = 0
    private var outputPower: Float = 0
    private var inputPower: Float = 0
    private let powerSmoothing: Float
    /// The calibrated (or loaded) filter, to go back to if learning goes wrong.
    private var trustedWeights: [Float]?
    /// Samples in a row the output has been much louder than the input.
    private var divergingFor = 0
    private var scratch = [Float](repeating: 0, count: LoopbackCanceller.taps)

    private let sincTable: [[Float]]

    public init(sampleRate: Double, weights: [Float]? = nil) {
        self.sampleRate = sampleRate
        hop = max(Int(sampleRate / 2), 64)
        window = max(Int(sampleRate / 2), 64)
        fineWindow = max(Int(0.046 * sampleRate), 32)
        fineHop = fineWindow / 2
        attack = Float(1 / (0.001 * sampleRate))
        release = Float(1 / (0.05 * sampleRate))
        powerSmoothing = Float(1 / (0.02 * sampleRate))
        if let weights, weights.count == Self.taps {
            self.weights = weights
            trustedWeights = weights
            isCalibrated = true
        } else {
            self.weights = [Float](repeating: 0, count: Self.taps)
        }
        sincTable = Self.makeSincTable()
    }

    public var status: Status {
        Status(
            delay: anchorDelay.map { $0 + drift * Double(nextOutput - anchorIndex) },
            drift: drift * sampleRate,
            secondsSinceMeasured: lastMeasured.map { Double(historyEnd - $0) / sampleRate },
            isCalibrating: calibrationLeft > 0,
            calibrationProgress: calibrationLength > 0 ? 1 - Double(calibrationLeft) / Double(calibrationLength) : 0,
            isCalibrated: isCalibrated,
            latency: historyEnd - nextOutput
        )
    }

    /// Learn fast for the next `seconds` of audio. The guitar must be silent
    /// (strings muted) and the Mac should be playing audio.
    public func startCalibration(seconds: Double) {
        calibrationLength = max(Int(seconds * sampleRate), 1)
        calibrationLeft = calibrationLength
    }

    public func cancelCalibration() {
        calibrationLeft = 0
        calibrationLength = 0
    }

    /// Feeds the same number of input and reference samples. Returns the
    /// cleaned input. Before the delay is found the input passes through
    /// unchanged; afterwards the output may trail the input slightly.
    public func process(input newInput: UnsafeBufferPointer<Float>, reference newReference: UnsafeBufferPointer<Float>) -> [Float] {
        let count = min(newInput.count, newReference.count)
        input.append(contentsOf: UnsafeBufferPointer(rebasing: newInput[0..<count]))
        reference.append(contentsOf: UnsafeBufferPointer(rebasing: newReference[0..<count]))

        if historyEnd - lastMeasurementAt >= hop, historyEnd - historyStart >= window * 2 + Int(0.06 * sampleRate) {
            lastMeasurementAt = historyEnd
            measureDelay()
        }
        if historyEnd - lastFineAt >= fineHop {
            lastFineAt = historyEnd
            measureFine()
        }

        var output: [Float] = []
        output.reserveCapacity(count + 64)
        estimateSum = 0
        while nextOutput < historyEnd {
            guard let delay = delay(at: nextOutput) else {
                output.append(input[nextOutput - historyStart])
                nextOutput += 1
                continue
            }
            // The newest reference sample the filter needs for this output.
            let needed = Int((Double(nextOutput + Self.lead) - delay).rounded(.down)) + Self.sincHalf
            guard needed < historyEnd else { break }
            output.append(cancel(at: nextOutput))
            nextOutput += 1
        }
        trimHistory()
        lastEstimatePower = output.isEmpty ? 0 : estimateSum / Float(output.count)
        return output
    }

    public func process(input: [Float], reference: [Float]) -> [Float] {
        input.withUnsafeBufferPointer { inputPointer in
            reference.withUnsafeBufferPointer { process(input: inputPointer, reference: $0) }
        }
    }

    // MARK: - Delay tracking

    private var historyEnd: Int { historyStart + input.count }

    private func delay(at index: Int) -> Double? {
        anchorDelay.map { $0 + drift * Double(index - anchorIndex) }
    }

    private func measureDelay() {
        // The window ends a little before the newest sample, so a negative
        // delay (input ahead of the Mac audio) can still be measured.
        let end = historyEnd - Int(0.06 * sampleRate)
        let start = end - window
        // Nothing to measure while the Mac is silent.
        let referencePower = power(reference, from: start - historyStart, count: window)
        guard AudioLevel.decibels(power: referencePower) > -70 else { return }
        let resumed = lastMacAudio.map { end - $0 > Int(8 * sampleRate) } ?? false
        lastMacAudio = end

        let center = start + window / 2
        let measurement: (delay: Double, match: Float)?
        if let predicted = delay(at: center) {
            let stale = lastMeasured.map { end - $0 > Int(3 * sampleRate) } ?? true
            let span = stale ? Int(0.007 * sampleRate) : 64
            let middle = Int(predicted.rounded())
            let lags = (middle - span)...(middle + span)
            var found = bestDelay(windowStart: start, lags: lags)
            if resumed {
                // After a pause in the Mac audio (backing track stopped) the
                // drift line can be far off: the delay keeps drifting and the
                // drift can reverse. Keep the nearby match only if it's clear
                // and not at the edge of the search; otherwise search the
                // whole range again.
                let atEdge = found.map { $0.delay <= Double(lags.lowerBound) + 1 || $0.delay >= Double(lags.upperBound) - 1 } ?? true
                if atEdge || (found?.match ?? -1) < strongMatch {
                    forgetDelay()
                    found = acquire(windowStart: start)
                }
            } else if !stale, end - lastWideCheck >= Int(2 * sampleRate) {
                // Every 2 s, look wider for a clearly better match, so a lock
                // on a side peak (music repeats itself) can't stick.
                lastWideCheck = end
                let wideSpan = Int(0.01 * sampleRate)
                if let wide = bestDelay(windowStart: start, lags: (middle - wideSpan)...(middle + wideSpan)),
                   wide.match >= 0.7, wide.match > (found?.match ?? -1) + 0.1 {
                    found = wide
                    measurements.removeAll()
                }
            }
            measurement = found
        } else {
            measurement = acquire(windowStart: start)
        }
        guard let measurement, measurement.match >= minimumMatch else { return }

        if let predicted = delay(at: center) {
            let residual = abs(measurement.delay - predicted)
            // Thresholds as time, so they mean the same at any sample rate:
            // ~70 µs off the line is a drift change, ~180 µs a likely false peak.
            let bend = max(1, 3 * sampleRate / 44_100)
            let far = max(2, 8 * sampleRate / 44_100)
            let side = measurement.delay > predicted ? 1 : -1
            if measurements.count >= 3, residual > bend {
                if measurement.match >= strongMatch {
                    // Clear matches off the line, twice in a row on the same
                    // side: the drift changed (it can reverse), so redraw the
                    // line from recent points. Once alone is just noise.
                    offLineCount = side == offLineSide ? offLineCount + 1 : 1
                    offLineSide = side
                    if offLineCount >= 2 {
                        let recent = center - Int(1.5 * sampleRate)
                        measurements.removeAll { $0.index < recent || abs($0.delay - measurement.delay) > far }
                        offLineCount = 0
                    }
                } else if residual > far {
                    return // weak and far off: more likely a false peak
                }
            } else {
                offLineCount = 0
            }
        } else if !isCalibrated {
            weights = [Float](repeating: 0, count: Self.taps)
            weights[Self.taps - 1 - Self.lead] = leastSquaresGain(windowStart: start, delay: measurement.delay)
        }
        measurements.append((center, measurement.delay))
        let horizon = center - Int(4 * sampleRate)
        measurements.removeAll { $0.index < horizon }
        fitDelayLine(at: center)
        lastMeasured = end
    }

    /// A quick measurement while locked: a short window searched a few
    /// samples around the line. Only clear matches inside the search count.
    private func measureFine() {
        guard anchorDelay != nil, let last = lastMeasured, historyEnd - last <= Int(3 * sampleRate),
              let newest = delay(at: historyEnd) else { return }
        let span = max(Int((8 * sampleRate / 44_100).rounded(.up)) + 2, 3)
        // Leave room after the window for a negative delay's reference samples.
        let end = historyEnd - max(0, span - Int(newest.rounded())) - 1
        let start = end - fineWindow
        let center = start + fineWindow / 2
        guard start - historyStart >= 0, let predicted = delay(at: center) else { return }
        let middle = Int(predicted.rounded())
        guard let found = bestDelay(windowStart: start, lags: (middle - span)...(middle + span), length: fineWindow),
              found.match >= fineMatch, abs(found.delay - predicted) < Double(span - 1) else { return }
        measurements.append((center, found.delay))
        let horizon = center - Int(4 * sampleRate)
        measurements.removeAll { $0.index < horizon }
        fitDelayLine(at: center)
        lastMeasured = end
    }

    /// Drops the delay so it is found again from scratch. Until then the input
    /// passes through and the status shows no delay.
    private func forgetDelay() {
        anchorDelay = nil
        drift = 0
        measurements.removeAll()
        offLineCount = 0
        aligned.removeAll()
    }

    /// Delay and drift from a least-squares line through recent measurements.
    private func fitDelayLine(at center: Int) {
        guard let latest = measurements.last else { return }
        anchorIndex = center
        guard measurements.count >= 3 else {
            anchorDelay = latest.delay
            return
        }
        // With enough quick measurements, fit only the last second so the
        // line follows turns; otherwise use all (up to 4 s).
        let lastSecond = measurements.filter { center - $0.index <= Int(sampleRate) }
        let points = lastSecond.count >= 8 ? lastSecond : measurements
        let n = Double(points.count)
        let meanT = points.reduce(0.0) { $0 + Double($1.index - center) } / n
        let meanD = points.reduce(0.0) { $0 + $1.delay } / n
        var covariance = 0.0, variance = 0.0
        for point in points {
            let t = Double(point.index - center) - meanT
            covariance += t * (point.delay - meanD)
            variance += t * t
        }
        let limit = 100 / sampleRate
        drift = variance > 0 ? min(max(covariance / variance, -limit), limit) : 0
        anchorDelay = meanD - drift * meanT
    }

    /// First search when the delay is unknown: −50…+250 ms on 8x-decimated
    /// signals over the last second, then refined at full rate.
    private func acquire(windowStart: Int) -> (delay: Double, match: Float)? {
        let factor = 8
        let length = window * 2
        let begin = windowStart + window - length
        let x = decimate(input, from: begin - historyStart, count: length, by: factor)
        let r = decimate(reference, from: begin - historyStart, count: length, by: factor)
        let maxLag = Int(0.25 * sampleRate) / factor
        let minLag = -Int(0.05 * sampleRate) / factor
        var best = (lag: 0, match: Float(-1))
        for lag in minLag...maxLag {
            let match = correlation(x, r, lag: lag, minimumOverlap: x.count / 2)
            if match > best.match { best = (lag, match) }
        }
        guard best.match > 0.3 else { return nil }
        let center = best.lag * factor
        return bestDelay(windowStart: windowStart, lags: (center - 12)...(center + 12))
    }

    /// Best lag in `lags` for the window, with a parabolic sub-sample peak.
    private func bestDelay(windowStart: Int, lags: ClosedRange<Int>, length: Int? = nil) -> (delay: Double, match: Float)? {
        let window = length ?? self.window
        var scores: [Float] = []
        scores.reserveCapacity(lags.count)
        for lag in lags {
            let referenceStart = windowStart - lag - historyStart
            guard referenceStart >= 0, referenceStart + window <= reference.count else {
                scores.append(-1)
                continue
            }
            scores.append(normalizedDot(input, from: windowStart - historyStart, reference, from: referenceStart, count: window))
        }
        guard let bestIndex = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[bestIndex] > -1 else { return nil }
        var offset = 0.0
        if bestIndex > 0, bestIndex < scores.count - 1 {
            let a = Double(scores[bestIndex - 1]), b = Double(scores[bestIndex]), c = Double(scores[bestIndex + 1])
            let curvature = a - 2 * b + c
            if curvature < 0 { offset = min(max(0.5 * (a - c) / curvature, -0.5), 0.5) }
        }
        return (Double(lags.lowerBound + bestIndex) + offset, scores[bestIndex])
    }

    private func leastSquaresGain(windowStart: Int, delay: Double) -> Float {
        let lag = Int(delay.rounded())
        let x = windowStart - historyStart
        let r = windowStart - lag - historyStart
        guard r >= 0, r + window <= reference.count else { return 0 }
        var numerator: Float = 0, denominator: Float = 0
        for k in 0..<window {
            numerator += input[x + k] * reference[r + k]
            denominator += reference[r + k] * reference[r + k]
        }
        return denominator > 0 ? numerator / denominator : 0
    }

    // MARK: - Cancellation

    /// Reference resampled so that alignedSample(n) ≈ reference[n − delay(n)].
    private func alignedSample(_ index: Int) -> Float {
        if index >= alignedStart, index < alignedStart + aligned.count {
            return aligned[index - alignedStart]
        }
        if aligned.isEmpty { alignedStart = index }
        // Fill forward to `index` (outputs advance one sample at a time).
        while alignedStart + aligned.count <= index {
            aligned.append(interpolate(at: alignedStart + aligned.count))
        }
        return index >= alignedStart ? aligned[index - alignedStart] : 0
    }

    private func interpolate(at index: Int) -> Float {
        guard let delay = delay(at: index) else { return 0 }
        let position = Double(index) - delay
        let base = Int(position.rounded(.down))
        let fraction = position - Double(base)
        let first = base - Self.sincHalf + 1 - historyStart
        guard first >= 0, first + 2 * Self.sincHalf <= reference.count else { return 0 }
        let row = sincTable[min(Int((fraction * Double(Self.fractionSteps)).rounded()), Self.fractionSteps)]
        var sum: Float = 0
        for k in 0..<(2 * Self.sincHalf) { sum += reference[first + k] * row[k] }
        return sum
    }

    private func cancel(at index: Int) -> Float {
        let taps = Self.taps
        let first = index + Self.lead - (taps - 1)
        var estimate: Float = 0
        var energy: Float = 0
        for k in 0..<taps {
            let value = alignedSample(first + k)
            scratch[k] = value
            estimate += weights[k] * value
            energy += value * value
        }
        let sample = input[index - historyStart]
        let error = sample - estimate
        estimateSum += estimate * estimate
        estimatePower += powerSmoothing * (estimate * estimate - estimatePower)
        outputPower += powerSmoothing * (error * error - outputPower)
        inputPower += powerSmoothing * (sample * sample - inputPower)

        var rate = playingRate
        if calibrationLeft > 0 {
            rate = fastRate
            calibrationLeft -= 1
            if calibrationLeft == 0 {
                isCalibrated = true
                calibrationLength = 0
                trustedWeights = weights
                onCalibrated?(weights)
            }
        } else {
            let squared = error * error
            smoothedError += (squared > smoothedError ? attack : release) * (squared - smoothedError)
            if AudioLevel.decibels(power: smoothedError) < quietLevel { rate = fastRate }
            // Learn only as much as the leftover is likely music: when the
            // guitar is far louder than the music estimate (or the music
            // pauses between drum hits) learning would only fit the guitar
            // and blow the filter up.
            rate *= estimatePower / (estimatePower + outputPower + 1e-12)
            if guardAgainstDivergence() { return sample }
        }
        // The floor (−50 dB per tap) keeps the fading tail of a drum hit
        // from making huge steps while the guitar plays loudly.
        let step = rate * error / (energy + Float(taps) * 1e-5)
        for k in 0..<taps { weights[k] += step * scratch[k] }
        return error
    }

    /// A working filter never makes the input much louder. If the output stays
    /// 6 dB above the input for 50 ms, go back to the calibrated filter.
    private func guardAgainstDivergence() -> Bool {
        guard outputPower > 4 * inputPower, inputPower > 1e-9 else {
            divergingFor = 0
            return false
        }
        divergingFor += 1
        guard divergingFor >= Int(0.05 * sampleRate) else { return false }
        divergingFor = 0
        weights = trustedWeights ?? [Float](repeating: 0, count: Self.taps)
        outputPower = inputPower
        return true
    }

    // MARK: - Housekeeping

    private func trimHistory() {
        // Keep ~2 s: enough for the acquisition search (1 s window + 250 ms
        // lag) and the filter.
        let keep = Int(2 * sampleRate)
        let removable = min(historyEnd - keep, nextOutput - Int(0.3 * sampleRate)) - historyStart
        if removable > Int(sampleRate) {
            input.removeFirst(removable)
            reference.removeFirst(removable)
            historyStart += removable
        }
        let alignedRemovable = min(nextOutput - Self.taps - alignedStart, aligned.count)
        if alignedRemovable > 4096 {
            aligned.removeFirst(alignedRemovable)
            alignedStart += alignedRemovable
        }
    }

    private static func makeSincTable() -> [[Float]] {
        (0...fractionSteps).map { step in
            let fraction = Double(step) / Double(fractionSteps)
            return ((-sincHalf + 1)...sincHalf).map { k in
                let d = Double(k) - fraction
                let sinc = abs(d) < 1e-9 ? 1.0 : sin(Double.pi * d) / (Double.pi * d)
                let blackman = 0.42 + 0.5 * cos(Double.pi * d / Double(sincHalf)) + 0.08 * cos(2 * Double.pi * d / Double(sincHalf))
                return Float(sinc * blackman)
            }
        }
    }
}

// MARK: - Small DSP helpers

private func power(_ s: [Float], from start: Int, count: Int) -> Float {
    guard start >= 0, count > 0, start + count <= s.count else { return 0 }
    var sum: Float = 0
    for k in start..<(start + count) { sum += s[k] * s[k] }
    return sum / Float(count)
}

private func normalizedDot(_ a: [Float], from aStart: Int, _ b: [Float], from bStart: Int, count: Int) -> Float {
    var ab: Float = 0, aa: Float = 0, bb: Float = 0
    a.withUnsafeBufferPointer { ap in
        b.withUnsafeBufferPointer { bp in
            for k in 0..<count {
                let x = ap[aStart + k], y = bp[bStart + k]
                ab += x * y
                aa += x * x
                bb += y * y
            }
        }
    }
    let denominator = (aa * bb).squareRoot()
    return denominator > 0 ? ab / denominator : -1
}

/// Correlation of x[n] with r[n − lag] over their overlap.
private func correlation(_ x: [Float], _ r: [Float], lag: Int, minimumOverlap: Int) -> Float {
    let xStart = max(lag, 0), rStart = max(-lag, 0)
    let count = min(x.count - xStart, r.count - rStart)
    guard count >= minimumOverlap else { return -1 }
    return normalizedDot(x, from: xStart, r, from: rStart, count: count)
}

private func decimate(_ s: [Float], from start: Int, count: Int, by factor: Int) -> [Float] {
    guard start >= 0, start + count <= s.count else { return [] }
    return stride(from: start, to: start + count - factor + 1, by: factor).map { first in
        var sum: Float = 0
        for k in first..<(first + factor) { sum += s[k] }
        return sum / Float(factor)
    }
}
