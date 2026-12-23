// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Meter is not the phase of the loudest kick. Compare complete rhythmic
/// windows on either side of a beat, then let independent structural changes
/// across the whole record vote for one of the four possible bar origins.
/// This is a conservative waveform heuristic, not a trained vocal/meter model.
enum DownbeatAnalysis {
    struct Boundary: Sendable {
        let beat: Int
        let strength: Double
    }

    struct Result: Sendable {
        let beatIndex: Int
        /// Margin between the winning and runner-up meter hypotheses, scaled
        /// by independent evidence. Separate from transient/grid confidence.
        let confidence: Double
        let scores: [Double]
        let boundaries: [Boundary]
    }

    static func analyze(
        grid: BeatGridMap, duration: TimeInterval, rgb: [RGBWaveformSample],
        fallback: Int = 0
    ) -> Result {
        let fallback = ((fallback % 4) + 4) % 4
        func uncertain(_ scores: [Double] = [0, 0, 0, 0], _ boundaries: [Boundary] = []) -> Result {
            Result(beatIndex: fallback, confidence: 0, scores: scores, boundaries: boundaries)
        }
        guard grid.isUsable, duration.isFinite, duration > 0,
            rgb.count >= 128, grid.nominalBPM >= 30, grid.nominalBPM <= 400
        else { return uncertain() }
        let endBeat = grid.beat(at: duration)
        guard endBeat.isFinite else { return uncertain() }
        let count = Int(min(32_768, max(0, endBeat.rounded(.down))))
        guard count >= 48 else { return uncertain() }

        // Beat-synchronous band means and peaks include the complete attack
        // and decay, not a single RGB sample at an approximate onset time.
        let rate = Double(rgb.count) / duration
        var features = Array(repeating: [Double](repeating: 0, count: 6), count: count)
        for beat in 0..<count {
            let lower = min(max(Int(grid.time(forBeat: Double(beat)) * rate), 0), rgb.count - 1)
            let upper = min(max(Int(grid.time(forBeat: Double(beat + 1)) * rate), lower + 1), rgb.count)
            for index in lower..<upper {
                let sample = rgb[index]
                for band in 0..<3 {
                    let raw = Double(band == 0 ? sample.low : band == 1 ? sample.mid : sample.high)
                    let value = raw.isFinite ? max(raw, 0) : 0
                    features[beat][band] += value / Double(upper - lower)
                    features[beat][band + 3] = max(features[beat][band + 3], value)
                }
            }
        }
        for band in 0..<6 {
            let scale = max(0.04, features.reduce(0) { $0 + $1[band] } / Double(count))
            for beat in 0..<count { features[beat][band] /= scale }
        }
        var prefix = Array(repeating: [Double](repeating: 0, count: 6), count: count + 1)
        for beat in 0..<count {
            for band in 0..<6 { prefix[beat + 1][band] = prefix[beat][band] + features[beat][band] }
        }
        let local = vote(prefix: prefix, count: count, widths: [4, 8], fallback: fallback)
        // A changing two-bar drum pattern or a fill can move the local
        // contrast maximum by one beat. Compare longer musical sections as
        // independent evidence, not additional votes for the same event.
        let structural = vote(prefix: prefix, count: count, widths: [16, 32], fallback: fallback)
        return select(local: local, structural: structural)
    }

    static func select(local: Result, structural: Result) -> Result {
        let supporting = structural.boundaries.filter { $0.beat % 4 == structural.beatIndex }
        let span = (supporting.last?.beat ?? 0) - (supporting.first?.beat ?? 0)
        if structural.confidence >= 0.40,
           structural.confidence >= local.confidence + 0.12,
           supporting.count >= 5, span >= 128 {
            return structural
        }
        return local
    }

    private static func vote(prefix: [[Double]], count: Int, widths: [Int], fallback: Int) -> Result {
        func uncertain(_ scores: [Double] = [0, 0, 0, 0], _ boundaries: [Boundary] = []) -> Result {
            Result(beatIndex: fallback, confidence: 0, scores: scores, boundaries: boundaries)
        }
        let widthLimit = widths.max() ?? 8
        // Both sides of the prominence check must have measured novelty;
        // zeros outside the valid window are not structural changes.
        let edgeMargin = widthLimit + 4
        guard count > edgeMargin * 2 else { return uncertain() }
        var novelty = [Double](repeating: 0, count: count)
        for beat in widthLimit..<(count - widthLimit) {
            // Four/eight-beat windows cancel a recurring backbeat or a louder
            // third kick. Those accents alone are not evidence of beat one.
            for width in widths {
                var distance = 0.0
                for band in 0..<6 {
                    let before = (prefix[beat][band] - prefix[beat - width][band]) / Double(width)
                    let after = (prefix[beat + width][band] - prefix[beat][band]) / Double(width)
                    distance += abs(after - before) * (band < 3 ? 1 : 0.35)
                }
                novelty[beat] += distance / 8.1
            }
        }
        var candidates: [Boundary] = []
        for beat in edgeMargin..<(count - edgeMargin) {
            let value = novelty[beat]
            guard value >= 0.045,
                value > novelty[beat - 1], value >= novelty[beat + 1],
                value >= novelty[beat - 2], value >= novelty[beat + 2]
            else { continue }
            // A ramp/long wash provides much less meter evidence than a
            // localized change. Do not turn a broad plateau into certainty.
            let background = (novelty[beat - 4] + novelty[beat + 4]) * 0.5
            let prominence = max(value - background, 0)
            guard prominence >= 0.012 else { continue }
            candidates.append(Boundary(beat: beat, strength: sqrt(value * prominence)))
        }
        // Non-maximum suppression: a fill and its following impact must not
        // contribute several independent votes for the same section change.
        var boundaries: [Boundary] = []
        for candidate in candidates.sorted(by: { $0.strength > $1.strength }) {
            if !boundaries.contains(where: { abs($0.beat - candidate.beat) < 8 }) {
                boundaries.append(candidate)
            }
        }
        boundaries.sort { $0.beat < $1.beat }
        guard boundaries.count >= 3 else { return uncertain([0, 0, 0, 0], boundaries) }
        // Cap single-event influence: one huge drop must not outvote all the
        // less explosive structural changes elsewhere in a long record.
        let sorted = boundaries.map(\.strength).sorted()
        let cap = max(sorted[sorted.count / 2] * 2, 0.02)
        var scores = [Double](repeating: 0, count: 4)
        for boundary in boundaries { scores[boundary.beat % 4] += min(boundary.strength, cap) }
        let order = scores.indices.sorted { scores[$0] > scores[$1] }
        let best = order[0]
        let second = order[1]
        let margin = (scores[best] - scores[second]) / max(scores[best], 0.000_001)
        let support = boundaries.filter { $0.beat % 4 == best }.count
        let confidence = min(0.95, margin * min(Double(support) / 6, 1))
        guard support >= 3, confidence >= 0.18 else { return uncertain(scores, boundaries) }
        return Result(beatIndex: best, confidence: confidence, scores: scores, boundaries: boundaries)
    }
}
