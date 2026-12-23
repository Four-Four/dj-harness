// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import AVFoundation
import Foundation

enum PhraseAnalyzer {

    /// Builds the same DJ-oriented phrase map from the spectral and level
    /// features already produced by TrackAnalyzer. This removes a complete
    /// second decode of every uncached track while retaining full-rate PCM for
    /// the beat grid and compact 480 Hz features for arrangement semantics.
    nonisolated static func analyze(
        rgbWaveform: [RGBWaveformSample],
        levelEnvelope: [Float],
        levelEnvelopeRate: Double,
        bpm: Double,
        beatOffset: TimeInterval,
        duration: TimeInterval
    ) -> PhraseAnalysis {
        guard bpm.isFinite,
              duration.isFinite,
              beatOffset.isFinite,
              levelEnvelopeRate.isFinite,
              (20...400).contains(bpm),
              duration > 0, duration <= 2 * 60 * 60,
              levelEnvelopeRate > 0,
              !rgbWaveform.isEmpty else {
            return PhraseAnalysis(sections: [], confidence: 0)
        }
        let barDuration = 240 / bpm
        let origin = min(max(beatOffset, 0), duration)
        let barCount = max(1, Int(ceil(max(duration - origin, 0) / barDuration)))
        var energy = Array(repeating: 0.0, count: barCount)
        var energyCounts = Array(repeating: 0, count: barCount)
        var lowEnergy = Array(repeating: 0.0, count: barCount)
        var midEnergy = Array(repeating: 0.0, count: barCount)
        var highEnergy = Array(repeating: 0.0, count: barCount)
        var transientEnergy = Array(repeating: 0.0, count: barCount)
        var vocalEnergy = Array(repeating: 0.0, count: barCount)
        var spectralCounts = Array(repeating: 0, count: barCount)

        func bar(at time: TimeInterval) -> Int {
            min(max(Int(floor(max(time - origin, 0) / barDuration)), 0), barCount - 1)
        }
        for (index, sample) in levelEnvelope.enumerated() {
            let value = sample.isFinite ? Double(max(sample, 0)) : 0
            let destination = bar(at: (Double(index) + 0.5) / levelEnvelopeRate)
            energy[destination] += value * value
            energyCounts[destination] += 1
        }
        var previousMagnitude: Float = 0
        let rgbRate = Double(rgbWaveform.count) / duration
        for (index, sample) in rgbWaveform.enumerated() {
            let destination = bar(at: (Double(index) + 0.5) / rgbRate)
            let low = max(sample.low, 0)
            let mid = max(sample.mid, 0)
            let high = max(sample.high, 0)
            let magnitude = max(low, mid, high)
            let transient = max(magnitude - previousMagnitude * 0.82, 0)
            previousMagnitude = magnitude
            lowEnergy[destination] += Double(low * low)
            midEnergy[destination] += Double(mid * mid)
            highEnergy[destination] += Double(high * high)
            transientEnergy[destination] += Double(transient * transient)
            vocalEnergy[destination] += Double(sample.vocal * sample.vocal)
            spectralCounts[destination] += 1
        }

        let absoluteRMS = energy.indices.map { index in
            sqrt(energy[index] / Double(max(energyCounts[index], 1)))
        }
        let peak = max(absoluteRMS.max() ?? 0, 0.000_001)
        let barEnergy = absoluteRMS.map {
            min(max(1 + 20 * log10(max($0 / peak, 0.000_001)) / 24, 0), 1)
        }
        let bassWeight = energy.indices.map { index -> Double in
            let total = lowEnergy[index] + midEnergy[index] + highEnergy[index]
            return lowEnergy[index] / max(total, 0.000_000_1)
        }
        let midWeight = energy.indices.map { index -> Double in
            let total = lowEnergy[index] + midEnergy[index] + highEnergy[index]
            return midEnergy[index] / max(total, 0.000_000_1)
        }
        let brightness = energy.indices.map { index -> Double in
            let total = lowEnergy[index] + midEnergy[index] + highEnergy[index]
            return highEnergy[index] / max(total, 0.000_000_1)
        }
        let rawRhythm = energy.indices.map {
            sqrt(transientEnergy[$0] / Double(max(spectralCounts[$0], 1)))
        }
        let rawVocals = energy.indices.map {
            sqrt(vocalEnergy[$0] / Double(max(spectralCounts[$0], 1)))
        }
        var rhythm = rawRhythm
        let vocals = rawVocals.map { min(max($0, 0), 1) }
        normalizeLevel(&rhythm)

        // A self-similarity matrix makes boundaries respond to changes in the
        // record itself rather than to an assumed eight-bar template. Each row
        // is a bar-resolution RGB/energy/vocal descriptor.
        let descriptors = energy.indices.map { index in
            [barEnergy[index], bassWeight[index], midWeight[index], brightness[index], rhythm[index], vocals[index]]
        }
        let standardized = standardizedColumns(descriptors)
        let similarity = BarSimilarityBand(rows: standardized)
        let novelty = noveltyCurve(similarity: similarity, count: barCount)
        let boundaries = segmentedBoundaries(novelty: novelty, barCount: barCount)

        var sectionEnergy: [Double] = []
        var sectionBass: [Double] = []
        var sectionBrightness: [Double] = []
        var sectionRhythm: [Double] = []
        var sectionVocals: [Double] = []
        for pair in zip(boundaries, boundaries.dropFirst()) {
            let range = pair.0..<pair.1
            sectionEnergy.append(mean(barEnergy, range: range))
            sectionBass.append(mean(bassWeight, range: range))
            sectionBrightness.append(mean(brightness, range: range))
            sectionRhythm.append(mean(rhythm, range: range))
            sectionVocals.append(mean(vocals, range: range))
        }
        let classified = classifyWithMargins(
            relativeEnergy: sectionEnergy,
            bassWeight: sectionBass,
            brightness: sectionBrightness,
            rhythmicActivity: sectionRhythm,
            vocalActivity: sectionVocals
        )
        let sections = zip(boundaries, boundaries.dropFirst()).enumerated().map { index, pair in
            let start = pair.0 == 0 ? 0 : min(duration, origin + Double(pair.0) * barDuration)
            let end = min(duration, origin + Double(pair.1) * barDuration)
            return PhraseSection(
                start: start,
                end: max(start, end),
                kind: classified.kinds[index],
                energy: sectionEnergy[index]
            )
        }
        // Confidence is the classifier's winning-label margin, not track
        // dynamic range. A loud but structurally ambiguous record should not
        // claim more certainty than a quiet, clearly arranged one.
        let confidence = min(max(classified.margins.reduce(0, +) / Double(max(classified.margins.count, 1)), 0.05), 0.98)
        return PhraseAnalysis(sections: sections, confidence: confidence)
    }

    private nonisolated static func standardizedColumns(_ rows: [[Double]]) -> [[Double]] {
        guard let width = rows.first?.count, width > 0 else { return rows }
        var means = Array(repeating: 0.0, count: width)
        for row in rows { for column in 0..<min(width, row.count) { means[column] += row[column] } }
        means = means.map { $0 / Double(max(rows.count, 1)) }
        var deviations = Array(repeating: 0.0, count: width)
        for row in rows {
            for column in 0..<min(width, row.count) {
                let delta = row[column] - means[column]
                deviations[column] += delta * delta
            }
        }
        deviations = deviations.map { max(sqrt($0 / Double(max(rows.count, 1))), 0.035) }
        return rows.map { row in
            (0..<width).map { (row[$0] - means[$0]) / deviations[$0] }
        }
    }

    private nonisolated static func noveltyCurve(similarity: BarSimilarityBand, count: Int) -> [Double] {
        guard count > 1, similarity.count == count else { return Array(repeating: 0, count: count + 1) }
        var novelty = Array(repeating: 0.0, count: count + 1)
        for boundary in 1..<count {
            let radius = min(4, boundary, count - boundary)
            guard radius > 0 else { continue }
            var within = 0.0
            var cross = 0.0
            var samples = 0.0
            for offsetA in 0..<radius {
                for offsetB in 0..<radius {
                    let leftA = boundary - 1 - offsetA
                    let leftB = boundary - 1 - offsetB
                    let rightA = boundary + offsetA
                    let rightB = boundary + offsetB
                    within += (similarity[leftA, leftB] + similarity[rightA, rightB]) * 0.5
                    cross += similarity[leftA, rightB]
                    samples += 1
                }
            }
            novelty[boundary] = max((within - cross) / max(samples, 1), 0)
        }
        let peak = max(novelty.max() ?? 0, 0.000_001)
        return novelty.map { min(max($0 / peak, 0), 1) }
    }

    nonisolated static func segmentedBoundaries(novelty: [Double], barCount: Int) -> [Int] {
        guard barCount > 4 else { return [0, barCount] }
        // `origin` is the analyzed first downbeat. A novelty peak can select
        // where one phrase ends, but it must not move the four-bar lattice
        // itself. The old phase search could make every otherwise standard
        // 16-bar boundary one bar late because one strong change happened at
        // bar 17. Meter/grid repair owns a wrong downbeat; phrase segmentation
        // must remain referenced to the accepted downbeat.
        var points = [0]
        points.append(contentsOf: stride(from: 4, to: barCount, by: 4))
        if points.last != barCount { points.append(barCount) }
        var scores = Array(repeating: -Double.greatestFiniteMagnitude, count: points.count)
        var previous = Array(repeating: -1, count: points.count)
        scores[0] = 0
        for endIndex in 1..<points.count {
            // At most 64 bars (plus the special start-of-track candidate).
            // Avoid scanning all earlier points only to discard them below.
            for startIndex in [0] + Array(max(1, endIndex - 17)..<endIndex) {
                let length = points[endIndex] - points[startIndex]
                guard length >= 4 || endIndex == points.count - 1 else { continue }
                guard length <= 64 || startIndex == 0 else { continue }
                let periodicity: Double = switch length {
                case 16: 0.30
                case 32: 0.27
                case 24: 0.15
                case 8: 0.10
                case 12: 0.08
                case 4: -0.08
                default: length.isMultiple(of: 16) ? 0.12 : 0
                }
                let boundaryStrength = endIndex == points.count - 1 ? 0 : novelty[min(points[endIndex], novelty.count - 1)]
                let splitCost = endIndex == points.count - 1 ? 0 : 0.34
                let candidate = scores[startIndex] + periodicity + boundaryStrength * 0.78 - splitCost
                if candidate > scores[endIndex] {
                    scores[endIndex] = candidate
                    previous[endIndex] = startIndex
                }
            }
        }
        var selected: [Int] = []
        var cursor = points.count - 1
        while cursor >= 0 {
            selected.append(points[cursor])
            guard cursor > 0, previous[cursor] >= 0 else { break }
            cursor = previous[cursor]
        }
        selected = Array(Set(selected + [0, barCount])).sorted()
        return selected.count >= 2 ? selected : [0, barCount]
    }

    private nonisolated static func mean(_ values: [Double], range: Range<Int>) -> Double {
        guard !range.isEmpty else { return 0 }
        return range.reduce(0.0) { $0 + values[$1] } / Double(range.count)
    }

    private nonisolated static func classifyWithMargins(
        relativeEnergy rms: [Double],
        bassWeight: [Double],
        brightness: [Double],
        rhythmicActivity rhythm: [Double],
        vocalActivity vocals: [Double]
    ) -> (kinds: [PhraseKind], margins: [Double]) {
        guard !rms.isEmpty else { return ([], []) }
        let median = rms.sorted()[rms.count / 2]
        var kinds: [PhraseKind] = []
        var margins: [Double] = []
        for index in rms.indices {
            let previous = index > 0 ? rms[index - 1] : rms[index]
            let next = index + 1 < rms.count ? rms[index + 1] : rms[index]
            let rise = rms[index] - previous
            let nextRise = next - rms[index]
            let sparse = min(max((median - rms[index] + 0.04) / 0.28, 0), 1)
            let impact = min(max((rise + (bassWeight[index] - (index > 0 ? bassWeight[index - 1] : bassWeight[index])) * 0.45 + 0.04) / 0.24, 0), 1)
            let build = min(max((nextRise + 0.04) / 0.22, 0), 1)
            let vocal = min(max(vocals[index], 0), 1)
            var scores: [(PhraseKind, Double)] = [
                (.verse, 0.42 + (1 - abs(rms[index] - median)) * 0.12),
                (.chorus, vocal * 0.62 + rms[index] * 0.25 + rhythm[index] * 0.13),
                (.breakdown, sparse * 0.72 + (1 - bassWeight[index]) * 0.16),
                (.build, build * 0.70 + brightness[index] * 0.12),
                (.drop, impact * 0.70 + rms[index] * 0.18 + bassWeight[index] * 0.12)
            ]
            if index == 0 { scores.append((.intro, 0.92)) }
            if index == rms.count - 1 { scores.append((.outro, 0.90)) }
            scores.sort { $0.1 > $1.1 }
            kinds.append(scores[0].0)
            margins.append(min(max((scores[0].1 - (scores.dropFirst().first?.1 ?? 0)) / 0.45, 0.05), 0.98))
        }
        return (kinds, margins)
    }

    private nonisolated static func normalizeLevel(_ values: inout [Double]) {
        let peak = max(values.max() ?? 0, 0.000_000_1)
        values = values.map { min(max($0 / peak, 0), 1) }
    }
}
