// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Compare attack timing at independently detected section boundaries. A
/// recurring early bass pulse can outweigh a kick in the whole-track phase
/// histogram; it must not outrank clearer attacks at repeated musical changes.
enum StructuralPhaseRecovery {
    struct Observation {
        let beat: Int
        let offset: Double
    }

    static func offsets(_ observations: [Observation], tolerance: Double) -> [Double] {
        var remaining = observations
        var result: [Double] = []
        for _ in 0..<2 {
            let sorted = remaining.filter { $0.offset.isFinite }.sorted { $0.offset < $1.offset }
            guard !sorted.isEmpty else { break }
            var left = 0, best = 0..<0
            for right in sorted.indices {
                while sorted[right].offset - sorted[left].offset > tolerance * 2 { left += 1 }
                if right - left + 1 > best.count { best = left..<(right + 1) }
            }
            let cluster = Array(sorted[best])
            let beats = Set(cluster.map(\.beat))
            guard beats.count >= 6, (beats.max() ?? 0) - (beats.min() ?? 0) >= 128 else { break }
            let centre = cluster[cluster.count / 2].offset
            result.append(centre)
            remaining.removeAll { abs($0.offset - centre) <= tolerance * 2 }
        }
        return result
    }

    static func clearer(_ proposed: DownbeatAnalysis.Result, than original: DownbeatAnalysis.Result) -> Bool {
        let oldWeight = original.scores.max() ?? 0
        let newWeight = proposed.scores.max() ?? 0
        let support = proposed.boundaries.filter { $0.beat % 4 == proposed.beatIndex }.map(\.beat)
        // Mean section contrast changes modestly for a sub-beat translation;
        // require improvement in both contrast and label margin, followed by
        // the separate attack-timing test (not confidence alone).
        return proposed.confidence >= 0.80 && proposed.confidence >= original.confidence + 0.08
            && newWeight > max(oldWeight * 1.10, 0.1)
            && support.count >= 6 && (support.max() ?? 0) - (support.min() ?? 0) >= 128
    }

    static func recover(_ grid: BeatGridMap, original: DownbeatAnalysis.Result,
                        rgb: [RGBWaveformSample], duration: Double) -> BeatGridMap? {
        guard grid.isUsable, (40...240).contains(grid.nominalBPM),
              duration.isFinite, duration > 0, duration <= 7_200,
              (1_001...262_144).contains(rgb.count),
              original.confidence >= 0.3, original.confidence < 0.87,
              let first = grid.anchors.first, let last = grid.anchors.last else { return nil }
        let events = original.boundaries.filter { $0.beat % 4 == original.beatIndex }
        guard events.count >= 6 else { return nil }
        let rate = Double(rgb.count) / duration
        guard (100...48_000).contains(rate) else { return nil }
        let high = BeatAttackRefinement.fastAttacks(rgb.map(\.high), rate: rate)
        let mid = BeatAttackRefinement.fastAttacks(rgb.map(\.mid), rate: rate)
        let bright = high.indices.map { high[$0] * 0.7 + mid[$0] * 0.3 }
        let window = 60 / grid.nominalBPM * 0.38
        var observations: [Observation] = []
        for event in events {
            let time = grid.time(forBeat: Double(event.beat))
            let a = max(1, Int((time - window) * rate)), b = min(rgb.count - 2, Int((time + window) * rate))
            guard a < b else { continue }
            var peak = a
            for i in a...b where bright[i] > bright[peak] { peak = i }
            guard peak > a, peak < b, bright[peak] >= 0.04 else { continue }
            observations.append(.init(beat: event.beat, offset: (Double(peak) + 0.5) / rate - time))
        }
        var best: (grid: BeatGridMap, confidence: Double)?
        for offset in offsets(observations, tolerance: max(0.012, 3 / rate)) {
            guard abs(offset) > 0.060, abs(offset) < window - 0.010,
                  first.time + offset >= 0, last.time + offset <= duration else { continue }
            let moved = BeatGridMap(nominalBPM: grid.nominalBPM, downbeatBeatIndex: grid.downbeatBeatIndex,
                anchors: grid.anchors.map { .init(beat: $0.beat, time: $0.time + offset, confidence: $0.confidence) }, confidence: grid.confidence)
            let meter = DownbeatAnalysis.analyze(grid: moved, duration: duration, rgb: rgb, fallback: grid.downbeatBeatIndex)
            guard clearer(meter, than: original),
                  MetricalPhaseRecovery.attacksSupport(meter.boundaries.filter { $0.beat % 4 == meter.beatIndex },
                    grid: moved, rgb: rgb, duration: duration, comparisonOffsets: [-offset]),
                  meter.confidence > (best?.confidence ?? 0) else { continue }
            best = (moved.withDownbeat(meter), meter.confidence)
        }
        return best?.grid
    }
}
