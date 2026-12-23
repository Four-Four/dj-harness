// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Chooses between a fixed uniform grid and a dynamic beat sequence from the
/// detected beats, then solves the fixed grid robustly. A fixed grid is
/// preferred whenever the inter-beat intervals are steady, because a single
/// (bpm, offset) pair is what Sync, loops and phrase math want; a dynamic
/// grid is kept only for material whose tempo genuinely moves.
enum GridSolver {
    enum Mode: String, Sendable { case fixed, dynamic }

    struct Solution: Equatable, Sendable {
        let mode: Mode
        let bpm: Double
        let firstBeat: TimeInterval
        let beats: [TimeInterval]
        let residualMilliseconds: Double
        let confidence: Double
        let intervalVariation: Double
        let needsReview: Bool
    }

    static let huberDelta = 0.020

    /// Detected beat times: the strongest onset within ±17% of a period around
    /// each predicted grid beat, with parabolic sub-frame interpolation. Beats
    /// with no supporting onset are left out so the solver sees evidence only.
    static func detectBeats(onsets: [Float], rate: Double, bpm: Double, offset: TimeInterval,
                            duration: TimeInterval, minimumStrength: Float = 0.018) -> [TimeInterval] {
        guard rate > 0, bpm > 0, onsets.count > 8 else { return [] }
        let period = 60 / bpm
        let radius = max(2, Int((period * 0.17 * rate).rounded()))
        var beats: [TimeInterval] = []
        var time = offset
        while time < duration {
            let center = Int((time * rate).rounded())
            let lower = max(center - radius, 1), upper = min(center + radius, onsets.count - 2)
            if lower <= upper {
                var best = lower
                for index in lower...upper where onsets[index] > onsets[best] { best = index }
                if onsets[best] >= minimumStrength {
                    let left = Double(onsets[best - 1]), middle = Double(onsets[best]), right = Double(onsets[best + 1])
                    let denominator = left - 2 * middle + right
                    let fraction = abs(denominator) > 1e-9 ? min(max(0.5 * (left - right) / denominator, -0.5), 0.5) : 0
                    beats.append((Double(best) + fraction) / rate)
                }
            }
            time += period
        }
        return beats
    }

    /// Robust coefficient of variation of the inter-beat intervals: scaled
    /// median absolute deviation over the median, so a handful of missed or
    /// doubled detections cannot push a steady track into dynamic mode.
    static func intervalVariation(_ beats: [TimeInterval]) -> Double {
        guard beats.count >= 3 else { return 0 }
        let intervals = zip(beats.dropFirst(), beats).map { $0 - $1 }.filter { $0.isFinite && $0 > 0 }.sorted()
        guard intervals.count >= 2 else { return 0 }
        let median = intervals[intervals.count / 2]
        guard median > 0 else { return 0 }
        let deviations = intervals.map { abs($0 - median) }.sorted()
        let mad = deviations[deviations.count / 2]
        return 1.4826 * mad / median
    }

    /// Huber-loss fit of a uniform grid to the detected beats. Stage one is a
    /// coarse global search over period and offset; stage two refines both
    /// with shrinking steps; stage three re-centres the offset at sub-frame
    /// resolution against a low-band onset function when one is supplied.
    static func solveFixed(beats: [TimeInterval], onsetFunction: [Float]?, onsetRate: Double,
                           seedBPM: Double?) -> Solution? {
        guard beats.count >= 4 else { return nil }
        let intervals = zip(beats.dropFirst(), beats).map { $0 - $1 }.filter { $0 > 0.15 && $0 < 2 }
        guard !intervals.isEmpty else { return nil }
        let median = intervals.sorted()[intervals.count / 2]
        let seedPeriod = seedBPM.map { $0 > 0 ? 60 / $0 : median } ?? median
        guard seedPeriod.isFinite, seedPeriod > 0.15 else { return nil }
        // The offset is parameterised at the centre of the span so a period step
        // moves the two ends symmetrically instead of sweeping the far end; with
        // the origin at the first beat, coordinate descent on (period, offset)
        // stalls in a diagonal valley a few hundredths of a BPM from the optimum.
        let centre = beats[beats.count / 2]

        func loss(period: Double, offset: Double) -> Double {
            var total = 0.0
            for beat in beats {
                let k = ((beat - offset) / period).rounded()
                let residual = beat - (offset + k * period)
                let a = abs(residual)
                total += a <= huberDelta ? 0.5 * residual * residual : huberDelta * (a - 0.5 * huberDelta)
            }
            return total
        }

        /// Best offset for a period: a phase scan when no guess exists, then
        /// shrinking-step refinement.
        func optimiseOffset(period: Double, guess: Double?) -> (offset: Double, loss: Double) {
            var offset = guess ?? centre
            var value = guess.map { loss(period: period, offset: $0) } ?? Double.infinity
            if guess == nil {
                for phase in 0..<48 {
                    let candidate = centre + period * Double(phase) / 48
                    let trial = loss(period: period, offset: candidate)
                    if trial < value { value = trial; offset = candidate }
                }
            }
            var step = period / (guess == nil ? 96 : 512)
            for _ in 0..<12 {
                var improved = false
                for delta in [step, -step] {
                    let trial = loss(period: period, offset: offset + delta)
                    if trial < value { value = trial; offset += delta; improved = true }
                }
                if !improved { step *= 0.5 }
            }
            return (offset, value)
        }

        var bestPeriod = seedPeriod, bestOffset = centre, bestLoss = Double.infinity
        // Stage one: annealed global search. Periods within ±3% of the seed,
        // offsets across one period.
        for step in 0...120 {
            let period = seedPeriod * (0.97 + 0.06 * Double(step) / 120)
            let candidate = GridSolver.scanOffset(period: period, centre: centre, loss: loss)
            if candidate.loss < bestLoss { bestLoss = candidate.loss; bestPeriod = period; bestOffset = candidate.offset }
        }
        // Stage two: period refinement with the offset re-optimised at every
        // step, shrinking until the period is settled to well under 0.001%.
        var periodStep = seedPeriod * 0.0005
        for _ in 0..<40 {
            var improved = false
            for delta in [periodStep, -periodStep] {
                let candidate = optimiseOffset(period: bestPeriod + delta, guess: bestOffset)
                if candidate.loss < bestLoss {
                    bestLoss = candidate.loss; bestPeriod += delta; bestOffset = candidate.offset; improved = true
                }
            }
            if !improved {
                periodStep *= 0.5
                if periodStep < seedPeriod * 1e-7 { break }
            }
        }
        let settled = optimiseOffset(period: bestPeriod, guess: bestOffset)
        bestOffset = settled.offset
        bestLoss = settled.loss
        // Stage three: sub-frame offset refinement against the onset function.
        if let onsets = onsetFunction, onsetRate > 0, onsets.count > 32 {
            bestOffset = refineOffset(period: bestPeriod, offset: bestOffset, onsets: onsets, rate: onsetRate)
        }
        // Residual and inlier statistics.
        var squares = 0.0, inliers = 0
        for beat in beats {
            let k = ((beat - bestOffset) / bestPeriod).rounded()
            let residual = beat - (bestOffset + k * bestPeriod)
            if abs(residual) <= 0.045 { squares += residual * residual; inliers += 1 }
        }
        let residualMs = inliers > 0 ? sqrt(squares / Double(inliers)) * 1_000 : 1_000
        let coverage = Double(inliers) / Double(beats.count)
        let confidence = min(max(exp(-residualMs / 25) * (0.4 + 0.6 * coverage), 0), 1)
        // Normalise the offset to the first grid line at or after the first beat.
        let firstK = ((beats[0] - bestOffset) / bestPeriod).rounded()
        let firstBeat = bestOffset + firstK * bestPeriod
        return Solution(mode: .fixed, bpm: 60 / bestPeriod, firstBeat: firstBeat, beats: beats,
                        residualMilliseconds: residualMs, confidence: confidence,
                        intervalVariation: intervalVariation(beats), needsReview: false)
    }

    private static func scanOffset(period: Double, centre: Double,
                                   loss: (Double, Double) -> Double) -> (offset: Double, loss: Double) {
        var offset = centre, value = Double.infinity
        for phase in 0..<48 {
            let candidate = centre + period * Double(phase) / 48
            let trial = loss(period, candidate)
            if trial < value { value = trial; offset = candidate }
        }
        var step = period / 96
        for _ in 0..<6 {
            var improved = false
            for delta in [step, -step] {
                let trial = loss(period, offset + delta)
                if trial < value { value = trial; offset += delta; improved = true }
            }
            if !improved { step *= 0.5 }
        }
        return (offset, value)
    }

    /// Cross-correlates a comb at the grid against the onset function over
    /// ±30 ms of offset and returns the offset with the strongest response.
    static func refineOffset(period: Double, offset: Double, onsets: [Float], rate: Double) -> Double {
        guard period > 0, rate > 0 else { return offset }
        let duration = Double(onsets.count) / rate
        let searchLimit = min(0.030, period * 0.25)
        let stepSeconds = max(1 / rate, 0.001)
        var bestOffset = offset, bestScore = -Double.infinity
        var shift = -searchLimit
        while shift <= searchLimit {
            let candidate = offset + shift
            var score = 0.0, count = 0
            var k = ceil((0 - candidate) / period)
            while true {
                let time = candidate + k * period
                if time >= duration { break }
                if time >= 0 {
                    let index = Int(time * rate)
                    if index < onsets.count { score += Double(onsets[index]); count += 1 }
                }
                k += 1
            }
            if count > 0 {
                score /= Double(count)
                if score > bestScore { bestScore = score; bestOffset = candidate }
            }
            shift += stepSeconds
        }
        return bestOffset
    }
}
