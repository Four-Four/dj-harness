// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// A bounded map of possible *next* exits, built once per incoming track in a
/// planning pass. This reserves arrangement/runway without loading a fifth
/// deck or pretending the following track has already been selected.
struct IncomingExitMap {
    struct Exit: Sendable {
        let start: Double
        let end: Double
        let bars: Int
        let quality: Double
    }
    struct Assessment: Sendable {
        let exit: Exit
        let playbackSeconds: Double
        let soloSeconds: Double
        let targetSeconds: Double
        let shortRecord: Bool
    }
    let exits: [Exit]
    let duration: Double
    let bpm: Double
    let firstBar: Double

    init(duration: Double, bpm: Double, grid: BeatGridMap?, audio: TrackAudioIntelligence?, rate: Double) {
        self.duration = duration
        self.bpm = bpm
        let firstBar = grid?.time(forBeat: Double(grid?.downbeatBeatIndex ?? 0)) ?? 0
        self.firstBar = firstBar
        guard duration.isFinite, duration > 0, bpm.isFinite, bpm > 0,
              rate.isFinite, rate > 0 else { exits = []; return }
        let bar = 240 / bpm
        let reserve = max(12 * rate, bar)
        var result: [Exit] = []
        for bars in [16, 32] {
            let length = Double(bars) * bar
            var starts = stride(from: firstBar, through: max(duration - length - reserve, firstBar), by: bar * 8).map { $0 }
            starts += (audio?.phrases ?? []).map { $0.start - length * 0.75 }
            let aligned = Set(starts.filter { $0 >= firstBar }.map { time in
                let beat = grid?.beat(at: time) ?? time * bpm / 60
                let anchor = Double(grid?.downbeatBeatIndex ?? 0)
                let snapped = anchor + ((beat - anchor) / 4).rounded() * 4
                return grid?.time(forBeat: snapped) ?? snapped * 60 / bpm
            })
            for start in aligned.sorted() where start + length + reserve <= duration {
                let frames = (0..<4).compactMap { audio?.transitionFrame(at: start + (Double($0) + 0.5) * length / 4) }
                let voice = frames.isEmpty ? 0.5 : frames.map(\.vocalPresence).reduce(0, +) / Double(frames.count)
                let groove = frames.isEmpty ? 0.4 : frames.map(\.rhythmicDensity).reduce(0, +) / Double(frames.count)
                // Vocal space is preferred, not a global veto: the unknown
                // successor may be instrumental. PCM confirmation still follows.
                let quality = (1 - min(max(voice, 0), 1)) * 0.7 + min(max(groove, 0), 1) * 0.3
                result.append(Exit(start: start, end: start + length, bars: bars, quality: quality))
            }
        }
        exits = result.sorted { $0.start < $1.start }
    }

    func assess(entry: Double, entranceBars: Int, rate: Double, targetSeconds: Double,
                minimumSolo: Double, bestChoice: Bool = false) -> Assessment? {
        guard entry.isFinite, entry >= firstBar - 0.001, rate.isFinite, rate > 0,
              targetSeconds.isFinite, targetSeconds > 0, bpm > 0 else { return nil }
        // A genuinely short record can finish early; a late cue in a long
        // record cannot manufacture a smaller residency target for itself.
        let entireRecordBudget = max((duration - firstBar) / rate - 12, 0)
        let target = min(targetSeconds, entireRecordBudget)
        let requiredSolo = bestChoice ? minimumSolo : min(minimumSolo, max(16, target * 0.28))
        let entranceEnd = entry + Double(entranceBars * 4) * 60 / bpm
        let beat = 60 / bpm / rate
        let window = MixCadencePolicy.window(average: targetSeconds, beatSeconds: beat)
        let earliestEnd = entry + max(target - window.early, 0) * rate
        let latestEnd = entry + (target + window.late) * rate
        let possible = exits.filter {
            $0.start >= entranceEnd + requiredSolo * rate - 0.001
                && (bestChoice || ($0.end >= earliestEnd && $0.end <= latestEnd))
        }
        guard let best = possible.max(by: {
            if bestChoice {
                // Equal-quality exits prefer the earlier opportunity, never
                // an arbitrary trip to the end of the incoming file.
                return $0.quality == $1.quality ? $0.start > $1.start : $0.quality < $1.quality
            }
            return $0.quality - MixCadencePolicy.penalty(deviation: ($0.end - entry) / rate - target, beatSeconds: beat)
                < $1.quality - MixCadencePolicy.penalty(deviation: ($1.end - entry) / rate - target, beatSeconds: beat)
        }) else { return nil }
        return Assessment(exit: best, playbackSeconds: (best.end - entry) / rate,
            soloSeconds: (best.start - entranceEnd) / rate, targetSeconds: target,
            shortRecord: target < targetSeconds)
    }
}

final class IncomingExitEvaluation {
    private struct Key: Hashable { let entry: Double; let bars: Int }
    private struct Cached { let value: IncomingExitMap.Assessment? }
    private var cache: [Key: Cached] = [:]
    let map: IncomingExitMap
    let rate: Double
    let target: Double
    let solo: Double
    let bestChoice: Bool
    init(map: IncomingExitMap, rate: Double, target: Double, solo: Double, bestChoice: Bool = false) {
        self.map = map; self.rate = rate; self.target = target; self.solo = solo
        self.bestChoice = bestChoice
    }
    func assess(entry: Double, bars: Int) -> IncomingExitMap.Assessment? {
        let key = Key(entry: entry, bars: bars)
        if let cached = cache[key] { return cached.value }
        let value = map.assess(entry: entry, entranceBars: bars, rate: rate, targetSeconds: target, minimumSolo: solo, bestChoice: bestChoice)
        cache[key] = Cached(value: value)
        return value
    }
}

enum PatientBlendOpportunity {
    /// Small tie-breaking preference, only after duration/solo/grid/vocal
    /// checks. No quota and no change to audio-audition viability thresholds.
    static func bonus(bars: Int, recent: [Int], vocalConflict: Double) -> Double {
        bars == 64 && !recent.suffix(3).contains(64) && vocalConflict < 0.25 ? 0.025 : 0
    }

    /// Preserve each available length before filling a bounded ranking pass.
    /// Strong short candidates cannot crowd all patient alternatives out.
    static func retainedIndices(lengths: [Int], limit: Int) -> [Int] {
        guard limit > 0 else { return [] }
        var indices: [Int] = []
        for length in [64, 32, 16] {
            if let index = lengths.firstIndex(of: length), indices.count < limit { indices.append(index) }
        }
        let reserved = Set(indices)
        indices += lengths.indices.filter { !reserved.contains($0) }.prefix(max(limit - indices.count, 0))
        return indices
    }
}
