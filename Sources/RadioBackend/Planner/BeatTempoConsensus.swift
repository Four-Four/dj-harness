// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// A full-track periodicity check around an already established tempo family.
/// A short regression through individual kick peaks can be biased by a fill;
/// this compares repeated attacks across the whole recording at a CONSTANT
/// tempo. It never inherits a prior section's tempo error.
enum BeatTempoConsensus {
    static func refine(onsets: [Float], sampleRate: Double, bpm: Double, beatOffset: Double) -> Double {
        guard onsets.count > 1_000, sampleRate.isFinite, sampleRate > 0,
              bpm.isFinite, (30...400).contains(bpm), beatOffset.isFinite, beatOffset >= 0 else { return bpm }
        let duration = Double(onsets.count) / sampleRate
        guard duration > 24, duration <= 86_400, beatOffset < duration else { return bpm }
        let beatCount = max(1, Int((duration - beatOffset) * bpm / 60) - 1)
        let strideBeats = max(1, beatCount / 512)
        let beats = Array(stride(from: 0, to: beatCount, by: strideBeats))
        let radius = max(1, Int(sampleRate * 0.002))
        func score(_ candidate: Double, phase: Double) -> Double {
            let period = sampleRate * 60 / candidate
            let origin = beatOffset * sampleRate + phase * period
            var sum = 0.0
            var count = 0
            for beat in beats {
                let position = origin + Double(beat) * period
                let index = Int(position.rounded())
                guard index > 1, index + 2 < onsets.count else { continue }
                // Two milliseconds of tolerance for peak quantization; still
                // far narrower than the old 80 ms per-beat search radius.
                var value: Float = 0
                for sample in max(0, index - radius)...min(onsets.count - 1, index + radius) {
                    value = max(value, onsets[sample])
                }
                sum += Double(value * value)
                count += 1
            }
            return count > 0 ? sum / Double(count) : 0
        }
        func bestPhase(_ candidate: Double, around center: Double, step: Double, count: Int) -> (Double, Double) {
            var best = (center, -Double.infinity)
            for offset in -count...count {
                let phase = center + Double(offset) * step
                let value = score(candidate, phase: phase)
                if value > best.1 { best = (phase, value) }
            }
            return best
        }
        // Tempo must not compensate for a bad phase anchor. Search a complete
        // beat here; offset placement is a separate step after tempo fitting.
        let baseline = bestPhase(bpm, around: 0, step: 0.015, count: 33)
        var bestBPM = bpm, best = baseline
        for step in -40...40 {
            let candidate = bpm * (1 + Double(step) * 0.0001)
            let result = bestPhase(candidate, around: 0, step: 0.015, count: 33)
            if result.1 > best.1 { bestBPM = candidate; best = result }
        }
        let coarse = bestBPM, coarsePhase = best.0
        for step in -8...8 {
            let candidate = coarse * (1 + Double(step) * 0.0000125)
            let result = bestPhase(candidate, around: coarsePhase, step: 0.0025, count: 6)
            if result.1 > best.1 { bestBPM = candidate; best = result }
        }
        // Don't turn unstructured/noisy material into spurious precision.
        return best.1 > max(baseline.1 * 1.12, 0.000_01) ? bestBPM : bpm
    }
}
