// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Recover a grid locked to a repeating bass body instead of the kick attack.
/// This is deliberately separate from the small timbral-offset refinement:
/// a large move needs bass-backed attacks, a clear advantage over the current
/// grid, and agreement across independent sections. No tempo is changed.
enum BeatPhaseRecovery {
    struct Evidence {
        let offset: Double
        let support: Double
        let beats: Int
        let sections: Int
    }

    static func evidence(grid: BeatGridMap, rgb: [RGBWaveformSample], duration: Double) -> Evidence? {
        guard grid.isUsable, duration.isFinite, (0...7_200).contains(duration), duration > 0,
              (1_001...262_144).contains(rgb.count),
              (40...240).contains(grid.nominalBPM),
              let last = grid.anchors.last, last.time <= duration + 60 / grid.nominalBPM,
              (64...32_768).contains(last.beat) else { return nil }
        let lastBeat = last.beat
        let rate = Double(rgb.count) / duration
        guard (100...48_000).contains(rate) else { return nil }
        let high = BeatAttackRefinement.fastAttacks(rgb.map(\.high), rate: rate)
        let mid = BeatAttackRefinement.fastAttacks(rgb.map(\.mid), rate: rate)
        var prefix = [Double](repeating: 0, count: rgb.count + 1)
        for i in rgb.indices {
            prefix[i + 1] = prefix[i] + Double(rgb[i].low.isFinite ? max(rgb[i].low, 0) : 0)
        }
        let preStart = Int((rate * -0.035).rounded()), preEnd = Int((rate * -0.008).rounded())
        let postStart = Int((rate * 0.008).rounded()), postEnd = Int((rate * 0.060).rounded())
        func mean(_ index: Int, _ start: Int, _ end: Int) -> Double {
            let a = min(max(index + start, 0), rgb.count), b = min(max(index + end, 0), rgb.count)
            return (prefix[b] - prefix[a]) / Double(max(b - a, 1))
        }
        var scores = [Float](repeating: 0, count: rgb.count)
        for i in rgb.indices {
            let after = mean(i, postStart, postEnd)
            let rise = after - mean(i, preStart, preEnd)
            scores[i] = (high[i] * 0.7 + mid[i] * 0.3) * Float(max(rise, 0))
        }
        let tolerance = max(0.008, 2 / rate)
        func consensus(window: Double, minimumOffset: Double, minimumBeatsPerSection: Int,
                       maximumOffset: Double? = nil) -> Evidence? {
            var observations: [(beat: Int, offset: Double, strength: Float, current: Float)] = []
            let step = max(1, lastBeat / 8_192)
            for beat in stride(from: 0, through: lastBeat, by: step) {
                let time = grid.time(forBeat: Double(beat))
                let a = max(1, Int((time - window) * rate)), b = min(scores.count - 2, Int((time + window) * rate))
                guard a < b else { continue }
                var peak = a, current: Float = 0
                for i in a...b {
                    if scores[i] > scores[peak] { peak = i }
                    if abs((Double(i) + 0.5) / rate - time) <= 0.020 { current = max(current, scores[i]) }
                }
                guard scores[peak] >= 0.003, peak > a, peak < b else { continue }
                // Require bass support for the strongest joint attack inside this
                // window. Never substitute a weaker peak to pass the evidence gate.
                let after = mean(peak, postStart, postEnd)
                let rise = after - mean(peak, preStart, preEnd)
                guard rise >= 0.025, rise >= after * 0.15 else { continue }
                observations.append((beat, (Double(peak) + 0.5) / rate - time, scores[peak], current))
            }
            guard observations.count >= 64 else { return nil }
            let strengths = observations.map(\.strength).sorted()
            let floor = strengths[strengths.count / 2] * 0.5
            let strong = observations.filter { $0.strength >= floor }
            guard strong.count >= 64 else { return nil }
            var centre = 0.0, count = 0
            for candidate in stride(from: -window + tolerance, through: window - tolerance, by: 0.001) {
                let votes = strong.reduce(0) { $0 + (abs($1.offset - candidate) <= tolerance ? 1 : 0) }
                if votes > count { centre = candidate; count = votes }
            }
            let support = Double(count) / Double(strong.count)
            guard support >= 0.80 else { return nil }
            let inliers = strong.filter { abs($0.offset - centre) <= tolerance }
            let offsets = inliers.map(\.offset).sorted()
            let offset = offsets[offsets.count / 2]
            guard abs(offset) > minimumOffset, abs(offset) < (maximumOffset ?? (window - tolerance)) else { return nil }
            let proposed = inliers.reduce(0.0) { $0 + Double($1.strength) }
            let existing = inliers.reduce(0.0) { $0 + Double($1.current) }
            guard proposed > max(existing * 3, 0.1) else { return nil }
            let chunks = Dictionary(grouping: strong, by: { $0.beat / 32 })
            let eligible = chunks.filter { $0.value.count >= minimumBeatsPerSection }
            let agreeing = eligible.filter { _, values in
                Double(values.filter { abs($0.offset - offset) <= tolerance }.count) / Double(values.count) >= 0.75
            }.keys.sorted()
            guard agreeing.count >= 3, Double(agreeing.count) >= Double(eligible.count) * 0.60,
                  let first = agreeing.first, let last = agreeing.last, last - first >= 2 else { return nil }
            return Evidence(offset: offset, support: support, beats: strong.count, sections: agreeing.count)
        }

        let beatDuration = 60 / grid.nominalBPM
        // Bridge the narrow bright-attack check and wide phase recovery. A
        // 60–80 ms kick-body delay can fall outside the former, while stronger
        // syncopated hits elsewhere in the beat spoil the latter's consensus.
        // Search near the existing beat, with the SAME bass support, 80% vote,
        // threefold advantage and distributed-section requirements. The 45 ms
        // minimum overlaps the narrow search's normal 60 ms reach.
        // Require at least half of each section's beats, so selecting only one
        // accent out of a wandering/swing pattern cannot manufacture consensus.
        // Search one consensus radius beyond the permitted correction. Without
        // that context, the edge guard silently reduced the 20%-beat range by
        // 8 ms: a reliable 79 ms attack at 140 BPM was rejected, then the wider
        // fallback compared it with stronger offbeats. Padding gathers the
        // complete peak; it does not enlarge the allowed correction or weaken
        // any cross-band, strength or distributed-section requirement.
        let nearLimit = min(0.090, beatDuration * 0.20)
        if let near = consensus(window: nearLimit + tolerance, minimumOffset: 0.045,
                                minimumBeatsPerSection: 16, maximumOffset: nearLimit) {
            return near
        }
        // Prefer a well-supported nearby attack over a larger phase move.
        // Larger failures still have the original wider recovery available.
        return consensus(window: beatDuration * 0.42, minimumOffset: 0.060, minimumBeatsPerSection: 8)
    }
}
