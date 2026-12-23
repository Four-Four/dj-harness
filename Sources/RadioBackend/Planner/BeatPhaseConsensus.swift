// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Fit beat phase only AFTER the global period has been refined. The original
/// implementation inspected the first 64 beats even for its final fit: a long
/// ambient intro could therefore decide the grid for an entire club track.
enum BeatPhaseConsensus {
    static func offset(onsets: [Float], sampleRate: Double, bpm: Double, fallback: Double) -> Double {
        guard sampleRate.isFinite, sampleRate > 0, bpm.isFinite, (30...400).contains(bpm),
              onsets.count > 32 else { return fallback }
        let period = 60 / bpm
        let bins = min(max(Int(ceil(period * sampleRate)), 32), 8_192)
        var evidence = [Double](repeating: 0, count: bins)
        var balanced = [Double](repeating: 0, count: bins)
        var section = [Double](repeating: 0, count: bins)
        var sectionPeaks: [Int] = []
        let sectionSamples = max(Int((32 * period * sampleRate).rounded()), 1)
        var total = 0.0
        for firstSample in stride(from: 0, to: onsets.count, by: sectionSamples) {
            let end = min(firstSample + sectionSamples, onsets.count)
            var sectionTotal = 0.0
            for index in firstSample..<end {
                let onset = onsets[index]
                guard onset.isFinite, onset > 0 else { continue }
                let beat = Double(index) / sampleRate / period
                let position = (beat - floor(beat)) * Double(bins)
                let first = min(Int(position), bins - 1)
                let fraction = position - Double(first)
                let weight = Double(onset) * Double(onset)
                section[first] += weight * (1 - fraction)
                section[(first + 1) % bins] += weight * fraction
                sectionTotal += weight
            }
            let peak = section.indices.max(by: { section[$0] < section[$1] }) ?? 0
            let spanWeight = Double(end - firstSample) / Double(sectionSamples)
            // Equal-duration sections have equal votes, not equal *sample*
            // amplitudes. Uniform/no-evidence sections do not get a vote.
            let hasEvidence = sectionTotal > 0.000_001
                && section[peak] > sectionTotal / Double(bins) * 2
            if hasEvidence, spanWeight >= 0.5 { sectionPeaks.append(peak) }
            for bin in 0..<bins {
                evidence[bin] += section[bin]
                if hasEvidence { balanced[bin] += section[bin] / sectionTotal * spanWeight }
                section[bin] = 0
            }
            total += sectionTotal
        }
        guard total > 0.000_001 else { return fallback }
        // Circular smoothing only at measurement resolution, never the old
        // 80 ms onset hunt that made a kick and an offbeat interchangeable.
        func smoothed(_ values: [Double]) -> [Double] {
            values.indices.map { index in
                values[index] * 0.5 + values[(index + bins - 1) % bins] * 0.25
                    + values[(index + 1) % bins] * 0.25
            }
        }
        var scores = smoothed(evidence)
        guard var peak = scores.indices.max(by: { scores[$0] < scores[$1] }),
              scores[peak] > total / Double(bins) * 2 else { return fallback }
        if sectionPeaks.count >= 4 {
            let votes = smoothed(balanced)
            let consensus = votes.indices.max(by: { votes[$0] < votes[$1] }) ?? peak
            let supported = sectionPeaks.filter {
                let distance = abs($0 - consensus)
                return min(distance, bins - distance) <= max(3, bins / 32)
            }.count
            // Leave ordinary precise fits untouched. Override only when a
            // clear majority of sections contradict an amplitude-dominated
            // global phase, with twice as much balanced evidence.
            if Double(supported) >= Double(sectionPeaks.count) * 0.55,
               votes[consensus] > votes[peak] * 2 {
                peak = consensus
                scores = votes
            }
        }
        let left = scores[(peak + bins - 1) % bins], right = scores[(peak + 1) % bins]
        let curvature = left - 2 * scores[peak] + right
        let fraction = abs(curvature) > 1e-12 ? min(max(0.5 * (left - right) / curvature, -0.5), 0.5) : 0
        let phase = (Double(peak) + fraction) / Double(bins)
        return (phase - floor(phase)) * period
    }
}
