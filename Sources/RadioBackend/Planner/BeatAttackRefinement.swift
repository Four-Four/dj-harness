// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// A kick's bright attack can precede its largest bass-envelope rise by tens
/// of milliseconds. Refine that fixed timbral offset, not the tempo or meter.
/// A narrow search around the existing kick grid excludes offbeat hats. Only
/// a repeatable majority across the track may move the grid; ambiguous music
/// keeps its existing timing. Runs during analysis, never on a render thread.
enum BeatAttackRefinement {
    struct Evidence {
        let offset: Double
        let support: Double
        let beats: Int
    }

    static func evidence(grid: BeatGridMap, rgb: [RGBWaveformSample], duration: Double) -> Evidence? {
        guard grid.isUsable, duration.isFinite, duration > 0, rgb.count > 1_000,
              let lastBeat = grid.anchors.last?.beat, lastBeat >= 32 else { return nil }
        let rate = Double(rgb.count) / duration
        guard (100...48_000).contains(rate) else { return nil }
        let high = fastAttacks(rgb.map(\.high), rate: rate)
        let mid = fastAttacks(rgb.map(\.mid), rate: rate)
        let novelty = high.indices.map { high[$0] * 0.7 + mid[$0] * 0.3 }
        let before = min(0.060, 60 / grid.nominalBPM * 0.14)
        let after = min(0.030, before * 0.5)
        var observations: [(offset: Double, strength: Float)] = []
        // Bound very long recordings without preferring just their intros.
        let step = max(1, lastBeat / 8_192)
        for beat in stride(from: 0, through: lastBeat, by: step) {
            let time = grid.time(forBeat: Double(beat))
            let lower = max(1, Int((time - before) * rate))
            let upper = min(novelty.count - 2, Int((time + after) * rate))
            guard upper > lower else { continue }
            var peak = lower
            for i in (lower + 1)...upper where novelty[i] > novelty[peak] { peak = i }
            let strength = novelty[peak]
            guard strength >= 0.025, peak > lower, peak < upper else { continue }
            let left = Double(novelty[peak - 1]), middle = Double(strength), right = Double(novelty[peak + 1])
            let curve = left - 2 * middle + right
            let fraction = abs(curve) > 1e-12 ? min(max(0.5 * (left - right) / curve, -0.5), 0.5) : 0
            // Display bins span an interval; use its centre, not its left edge.
            let offset = (Double(peak) + fraction + 0.5) / rate - time
            observations.append((offset, strength))
        }
        guard observations.count >= 32 else { return nil }
        let strengths = observations.map(\.strength).sorted()
        let floor = strengths[strengths.count / 2] * 0.5
        let strong = observations.filter { $0.strength >= floor }
        guard strong.count >= 32 else { return nil }
        let tolerance = max(0.006, 2 / rate)
        var centre = 0.0, count = 0
        for candidate in stride(from: -before + 0.005, through: after - 0.005, by: 0.001) {
            let support = strong.reduce(0) { $0 + (abs($1.offset - candidate) <= tolerance ? 1 : 0) }
            if support > count { centre = candidate; count = support }
        }
        let support = Double(count) / Double(strong.count)
        guard support >= 0.75 else { return nil }
        let inliers = strong.filter { abs($0.offset - centre) <= tolerance }.map(\.offset).sorted()
        let offset = inliers[inliers.count / 2]
        guard abs(offset) < before - 0.003 else { return nil }
        return Evidence(offset: offset, support: support, beats: strong.count)
    }

    static func refine(_ grid: BeatGridMap, rgb: [RGBWaveformSample], duration: Double) -> BeatGridMap {
        // Large phase errors need independent cross-band/section evidence;
        // simply widening the narrow search would promote offbeat hats.
        let offset = BeatPhaseRecovery.evidence(grid: grid, rgb: rgb, duration: duration)?.offset
            ?? evidence(grid: grid, rgb: rgb, duration: duration)?.offset
        guard let offset,
              let first = grid.anchors.first, let last = grid.anchors.last else { return grid }
        // Don't clamp individual anchors: that would change the local tempo.
        // Keep the whole translation in-file, preserving every interval and
        // the beat-one identity even when the first beat is near sample zero.
        let shift = min(max(offset, -first.time), max(duration - last.time, 0))
        guard abs(shift) > 0.001 else { return grid }
        return BeatGridMap(nominalBPM: grid.nominalBPM, downbeatBeatIndex: grid.downbeatBeatIndex,
            anchors: grid.anchors.map { .init(beat: $0.beat, time: $0.time + shift, confidence: $0.confidence) },
            confidence: grid.confidence, downbeatConfidence: grid.downbeatConfidence)
    }

    static func fastAttacks(_ energy: [Float], rate: Double) -> [Float] {
        let radius = max(1, Int((rate * 0.003).rounded()))
        func smooth(_ values: [Float]) -> [Float] {
            var prefix = [Double](repeating: 0, count: values.count + 1)
            for i in values.indices { prefix[i + 1] = prefix[i] + Double(values[i].isFinite ? max(values[i], 0) : 0) }
            return values.indices.map { i in
                let lower = max(i - radius, 0), upper = min(i + radius + 1, values.count)
                return Float((prefix[upper] - prefix[lower]) / Double(upper - lower))
            }
        }
        let filtered = smooth(smooth(energy))
        var result = [Float](repeating: 0, count: energy.count)
        for i in 1..<(energy.count - 1) { result[i] = max(filtered[i + 1] - filtered[i - 1], 0) }
        let peak = result.max() ?? 0
        if peak > 1e-9 { for i in result.indices { result[i] /= peak } }
        return result
    }
}
