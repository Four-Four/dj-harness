// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// A syncopated bass pattern can fit a precise but half-beat-wrong grid.
/// Ordinary attack refinement intentionally cannot cross that ambiguity.
/// Permit it only when distributed section changes agree on a much clearer
/// meter AND those changes land on stronger bass/mid-backed transients.
enum MetricalPhaseRecovery {
    static func calibrate(_ grid: BeatGridMap, rgb: [RGBWaveformSample], duration: Double) -> BeatGridMap {
        let original = DownbeatAnalysis.analyze(grid: grid, duration: duration, rgb: rgb,
                                              fallback: grid.downbeatBeatIndex)
        if let corrected = StructuralPhaseRecovery.recover(grid, original: original, rgb: rgb, duration: duration) {
            return corrected
        }
        let unchanged = grid.withDownbeat(original)
        guard grid.isUsable, duration.isFinite, duration > 0, duration <= 7_200,
              rgb.count > 1_000, rgb.count <= 262_144,
              (40...240).contains(grid.nominalBPM), original.confidence < 0.70,
              let first = grid.anchors.first, let last = grid.anchors.last else { return unchanged }
        let half = 30 / grid.nominalBPM
        // Translate the entire grid, never clamp individual anchors or alter
        // the existing local tempo intervals. Recompute meter after moving.
        let shift = first.time >= half ? -half : half
        guard last.time + shift <= duration else { return unchanged }
        let candidate = BeatGridMap(nominalBPM: grid.nominalBPM, downbeatBeatIndex: grid.downbeatBeatIndex,
            anchors: grid.anchors.map { .init(beat: $0.beat, time: $0.time + shift, confidence: $0.confidence) },
            confidence: grid.confidence)
        let proposed = DownbeatAnalysis.analyze(grid: candidate, duration: duration, rgb: rgb,
                                              fallback: grid.downbeatBeatIndex)
        guard strongerMeter(original: original, proposed: proposed) else { return unchanged }
        let boundaries = proposed.boundaries.filter { $0.beat % 4 == proposed.beatIndex }
        guard attacksSupport(boundaries, grid: candidate, rgb: rgb, duration: duration) else { return unchanged }
        return candidate.withDownbeat(proposed)
    }

    static func strongerMeter(original: DownbeatAnalysis.Result, proposed: DownbeatAnalysis.Result) -> Bool {
        let support = proposed.boundaries.filter { $0.beat % 4 == proposed.beatIndex }.map(\.beat)
        return proposed.confidence >= 0.75 && proposed.confidence >= original.confidence + 0.25
            && support.count >= 6 && (support.max() ?? 0) - (support.min() ?? 0) >= 128
    }

    static func attacksSupport(_ boundaries: [DownbeatAnalysis.Boundary], grid: BeatGridMap,
                               rgb: [RGBWaveformSample], duration: Double, comparisonOffsets: [Double]? = nil) -> Bool {
        let rate = Double(rgb.count) / duration
        guard rate.isFinite, rate >= 100 else { return false }
        let low = BeatAttackRefinement.fastAttacks(rgb.map(\.low), rate: rate)
        let mid = BeatAttackRefinement.fastAttacks(rgb.map(\.mid), rate: rate)
        let high = BeatAttackRefinement.fastAttacks(rgb.map(\.high), rate: rate)
        func attack(at time: Double) -> Double {
            let lower = max(0, Int((time - 0.025) * rate))
            let upper = min(rgb.count - 1, Int((time + 0.025) * rate))
            guard lower <= upper else { return 0 }
            var best = 0.0
            for i in lower...upper {
                // A high-only hat cannot establish this evidence.
                best = max(best, Double((low[i] * 0.55 + mid[i] * 0.45) * (0.5 + high[i] * 0.5)))
            }
            return best
        }
        let half = 30 / grid.nominalBPM
        let comparisons = comparisonOffsets ?? [-half, half]
        guard !comparisons.isEmpty, comparisons.allSatisfy({ $0.isFinite && abs($0) <= 2 }) else { return false }
        var wins = 0, total = 0.0, oldTotal = 0.0
        var winningBeats: [Int] = []
        for event in boundaries {
            let time = grid.time(forBeat: Double(event.beat))
            let new = attack(at: time)
            let old = comparisons.map { attack(at: time + $0) }.max() ?? 0
            total += new; oldTotal += old
            if new >= 0.04 && new > old * 1.35 {
                wins += 1; winningBeats.append(event.beat)
            }
        }
        return wins >= 6 && Double(wins) >= Double(boundaries.count) * 0.60
            && total > oldTotal * 1.35
            && (winningBeats.max() ?? 0) - (winningBeats.min() ?? 0) >= 128
    }
}
