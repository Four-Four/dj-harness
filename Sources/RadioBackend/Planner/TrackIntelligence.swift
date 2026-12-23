// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

struct PhraseAudioIntelligence: Codable, Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let kind: PhraseKind
    let energy: Double
    let bassWeight: Double
    let brightness: Double
    let rhythmicDensity: Double
    let embedding: [Float]
    /// Learned voice evidence for this phrase, not a calibrated probability. Optional
    /// so analysis-cache records created before v3 remain decodable.
    let vocalPresence: Double?
    /// Gated programme level in dBFS. Optional keeps older cache records
    /// decodable while the intelligence version gate refreshes them.
    let loudnessDBFS: Double?
    /// Absolute positive spectral movement measured from the K-weighted
    /// envelope. Unlike the display waveform this is not normalized per track.
    let spectralFluxDBFS: Double?

    var vocalScore: Double { min(max(vocalPresence ?? 0.5, 0), 1) }
}

/// A short, locally measured slice used for transition planning. Phrase labels
/// answer "where are the musical sentences?"; these one-bar-scale frames
/// answer "what is actually happening inside this sentence?" so a single
/// vocal line or bass dropout cannot disappear inside an eight-bar average.
/// Current records use roughly one-bar slices.
struct TransitionAudioFrame: Codable, Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let energy: Double
    let bassWeight: Double
    let brightness: Double
    let rhythmicDensity: Double
    let vocalPresence: Double
    let loudnessDBFS: Double?
    let spectralFluxDBFS: Double?
}

struct TrackAudioIntelligence: Codable, Equatable, Sendable {
    // v12 rebuilds phrase-derived descriptors after the phrase lattice was
    // fixed to the accepted first downbeat. Old transition frames can carry
    // the same one-bar displacement as their cached phrase map.
    static let currentVersion = 12

    let version: Int
    let embedding: [Float]
    let phrases: [PhraseAudioIntelligence]
    let energy: Double
    let bassWeight: Double
    let brightness: Double
    let rhythmicDensity: Double
    let dynamicRange: Double
    let vocalPresence: Double?
    let loudnessDBFS: Double?
    let spectralFluxDBFS: Double?
    /// Optional keeps pre-v7 cache records decodable; `isCurrent` ensures they
    /// are refreshed before the paired transition planner uses them.
    let transitionFrames: [TransitionAudioFrame]?
    /// Fine source-time voice regions already displayed on the waveform.
    /// nil means unavailable/legacy; [] means analyzed with no detected voice.
    var vocalRegions: [VocalWaveformRegion]? = nil
    var stemVocalEvidence: StemVocalEvidence? = nil

    var isCurrent: Bool { validationIssue == nil }

    /// Distinguish an old schema from incomplete measurements in a fresh
    /// result. A version number alone did not explain failures before audition.
    var validationIssue: String? {
        guard version == Self.currentVersion else { return "analysis version \(version), expected \(Self.currentVersion)" }
        guard !embedding.isEmpty else { return "missing track embedding" }
        guard let frames = transitionFrames, !frames.isEmpty else { return "missing transition frames" }
        guard loudnessDBFS?.isFinite == true else { return "missing or invalid track loudness" }
        guard spectralFluxDBFS?.isFinite == true else { return "missing or invalid track spectral flux" }
        for (index, frame) in frames.enumerated() {
            if frame.loudnessDBFS?.isFinite != true || frame.spectralFluxDBFS?.isFinite != true {
                let missing = frame.loudnessDBFS?.isFinite != true ? "loudness" : "spectral flux"
                return String(format: "frame %d (%.6f–%.6fs) lacks %@", index, frame.start, frame.end, missing)
            }
        }
        guard vocalRegions.map(VocalWaveformRegion.isValidTimeline) ?? true else { return "invalid vocal timeline" }
        guard stemVocalEvidence?.isValid ?? true else { return "invalid stem vocal evidence" }
        return AnalysisMetadataValidation.intelligence(self)
    }
    var vocalScore: Double { min(max(vocalPresence ?? 0.5, 0), 1) }
}

extension TrackAudioIntelligence {
    /// Phrase and transition arrays are ordered during analysis. Binary lookup
    /// avoids repeated linear scans inside Magic Mix's nested planning loops.
    func phrase(at time: TimeInterval) -> PhraseAudioIntelligence? {
        interval(containing: time, in: phrases)
    }

    func transitionFrame(at time: TimeInterval) -> TransitionAudioFrame? {
        guard let transitionFrames else { return nil }
        return interval(containing: time, in: transitionFrames)
    }

    func vocalEvidence(at time: TimeInterval) -> Double {
        if let stemVocalEvidence { return stemVocalEvidence.value(at: time) }
        if let vocalRegions {
            return interval(containing: time, in: vocalRegions) == nil ? 0 : 0.85
        }
        return transitionFrame(at: time)?.vocalPresence ?? phrase(at: time)?.vocalScore ?? vocalScore
    }

    private func interval<T>(
        containing time: TimeInterval,
        in values: [T]
    ) -> T? where T: AudioTimeInterval {
        var lower = 0
        var upper = values.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if values[middle].start <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        let index = lower - 1
        guard values.indices.contains(index), time < values[index].end else { return nil }
        return values[index]
    }
}
private protocol AudioTimeInterval {
    var start: TimeInterval { get }
    var end: TimeInterval { get }
}

extension PhraseAudioIntelligence: AudioTimeInterval {}
extension TransitionAudioFrame: AudioTimeInterval {}
extension VocalWaveformRegion: AudioTimeInterval {}

enum TrackIntelligenceAnalyzer {
    private struct Descriptor {
        let embedding: [Float]
        let energy: Double
        let bassWeight: Double
        let brightness: Double
        let rhythmicDensity: Double
        let dynamicRange: Double
        let vocalPresence: Double
    }

    /// Produces a compact, deterministic audio embedding from the same
    /// high-resolution three-band signal used by the waveform renderer. This
    /// keeps the recommender private and avoids decoding the track a second
    /// time after the normal deck analysis.
    nonisolated static func analyze(
        rgbWaveform: [RGBWaveformSample],
        duration: TimeInterval,
        phrases: PhraseAnalysis,
        levelEnvelope: [Float],
        levelEnvelopeRate: Double
    ) -> TrackAudioIntelligence? {
        guard !rgbWaveform.isEmpty, duration.isFinite, duration > 0, duration <= 7_200 else { return nil }
        let track = descriptor(rgbWaveform, range: rgbWaveform.indices)
        let sourceSections = phrases.sections.isEmpty
            ? fallbackSections(duration: duration)
            : phrases.sections
        let phraseProfiles = sourceSections.compactMap { section -> PhraseAudioIntelligence? in
            let lower = min(max(Int((section.start / duration) * Double(rgbWaveform.count)), 0), rgbWaveform.count - 1)
            let upper = min(max(Int(ceil((section.end / duration) * Double(rgbWaveform.count))), lower + 1), rgbWaveform.count)
            guard lower < upper else { return nil }
            let value = descriptor(rgbWaveform, range: lower..<upper)
            return PhraseAudioIntelligence(
                start: section.start,
                end: section.end,
                kind: section.kind,
                energy: section.energy * 0.55 + value.energy * 0.45,
                bassWeight: value.bassWeight,
                brightness: value.brightness,
                rhythmicDensity: value.rhythmicDensity,
                embedding: value.embedding,
                vocalPresence: value.vocalPresence,
                loudnessDBFS: loudness(
                    levelEnvelope,
                    rate: levelEnvelopeRate,
                    start: section.start,
                    end: section.end
                ),
                spectralFluxDBFS: spectralFlux(
                    levelEnvelope,
                    rate: levelEnvelopeRate,
                    start: section.start,
                    end: section.end
                )
            )
        }
        let transitionFrames = sourceSections.flatMap { section -> [TransitionAudioFrame] in
            // Preserve eight slices for normal phrases, but never divide a
            // partial final phrase more finely than the measured envelope.
            // A 52 ms tail split eight ways used to produce one-sample flux
            // windows, invalidating the whole track before Auto Mix audition.
            let sectionDuration = max(section.end - section.start, 0)
            let measuredSlices = levelEnvelopeRate.isFinite && levelEnvelopeRate > 0
                ? min(sectionDuration * levelEnvelopeRate / 2, 8) : 8
            let usefulSubdivisionCount = sectionDuration > 0 ? max(1, Int(measuredSlices)) : 0
            return (0..<usefulSubdivisionCount).compactMap { subdivision in
                let start = section.start + sectionDuration * Double(subdivision) / Double(usefulSubdivisionCount)
                let end = section.start + sectionDuration * Double(subdivision + 1) / Double(usefulSubdivisionCount)
                let lower = min(max(Int((start / duration) * Double(rgbWaveform.count)), 0), rgbWaveform.count - 1)
                let upper = min(max(Int(ceil((end / duration) * Double(rgbWaveform.count))), lower + 1), rgbWaveform.count)
                guard lower < upper else { return nil }
                let value = descriptor(rgbWaveform, range: lower..<upper)
                return TransitionAudioFrame(
                    start: start,
                    end: end,
                    energy: value.energy,
                    bassWeight: value.bassWeight,
                    brightness: value.brightness,
                    rhythmicDensity: value.rhythmicDensity,
                    vocalPresence: value.vocalPresence,
                    loudnessDBFS: loudness(
                        levelEnvelope,
                        rate: levelEnvelopeRate,
                        start: start,
                        end: end
                    ),
                    spectralFluxDBFS: spectralFlux(
                        levelEnvelope,
                        rate: levelEnvelopeRate,
                        start: start,
                        end: end
                    )
                )
            }
        }
        return TrackAudioIntelligence(
            version: TrackAudioIntelligence.currentVersion,
            embedding: track.embedding,
            phrases: phraseProfiles,
            energy: track.energy,
            bassWeight: track.bassWeight,
            brightness: track.brightness,
            rhythmicDensity: track.rhythmicDensity,
            dynamicRange: track.dynamicRange,
            vocalPresence: track.vocalPresence,
            loudnessDBFS: gatedLoudnessDBFS(levelEnvelope),
            spectralFluxDBFS: spectralFluxDBFS(levelEnvelope),
            transitionFrames: transitionFrames
        )
    }

    /// A compact EBU-style relative gate over K-weighted short-window RMS
    /// values. It is an LUFS approximation rather than a standards-compliance
    /// meter, but preserves inter-track programme level for gain staging.
    nonisolated static func gatedLoudnessDBFS(
        _ envelope: [Float],
        range: Range<Int>? = nil
    ) -> Double? {
        let requested = range ?? envelope.indices
        let lower = min(max(requested.lowerBound, envelope.startIndex), envelope.endIndex)
        let upper = min(max(requested.upperBound, lower), envelope.endIndex)
        guard lower < upper else { return nil }

        var powers: [Double] = []
        powers.reserveCapacity(upper - lower)
        for index in lower..<upper {
            let sample = Double(envelope[index])
            guard sample.isFinite, sample >= 0 else { continue }
            let bounded = min(sample, 8)
            let power = bounded * bounded
            if power >= 0.000_000_1 { powers.append(power) } // -70 dBFS
        }
        guard !powers.isEmpty else { return -70 }
        let preliminaryPower = powers.reduce(0, +) / Double(powers.count)
        let relativeGate = max(preliminaryPower * 0.1, 0.000_000_1)
        let gated = powers.filter { $0 >= relativeGate }
        let meanPower = (gated.isEmpty ? powers : gated).reduce(0, +)
            / Double(max((gated.isEmpty ? powers : gated).count, 1))
        return min(max(10 * log10(max(meanPower, 0.000_000_1)), -70), 6)
    }

    nonisolated static func spectralFluxDBFS(
        _ envelope: [Float],
        range: Range<Int>? = nil
    ) -> Double? {
        let requested = range ?? envelope.indices
        let lower = min(max(requested.lowerBound, envelope.startIndex), envelope.endIndex)
        let upper = min(max(requested.upperBound, lower), envelope.endIndex)
        guard upper - lower > 1 else { return nil }

        var positivePower = 0.0
        var count = 0
        var previous = min(max(Double(envelope[lower]), 0), 8)
        for index in (lower + 1)..<upper {
            let current = min(max(Double(envelope[index]), 0), 8)
            let rise = max(current - previous, 0)
            positivePower += rise * rise
            count += 1
            previous = current
        }
        guard count > 0 else { return nil }
        return min(max(10 * log10(max(positivePower / Double(count), 0.000_000_001)), -90), 6)
    }

    private nonisolated static func loudness(
        _ envelope: [Float],
        rate: Double,
        start: TimeInterval,
        end: TimeInterval
    ) -> Double? {
        guard !envelope.isEmpty, rate.isFinite, rate > 0, end > start else { return nil }
        let lower = min(max(Int(floor(start * rate)), 0), envelope.count - 1)
        let upper = min(max(Int(ceil(end * rate)), lower + 1), envelope.count)
        return gatedLoudnessDBFS(envelope, range: lower..<upper)
    }

    private nonisolated static func spectralFlux(
        _ envelope: [Float],
        rate: Double,
        start: TimeInterval,
        end: TimeInterval
    ) -> Double? {
        guard !envelope.isEmpty, rate.isFinite, rate > 0, end > start else { return nil }
        guard envelope.count >= 2 else { return nil }
        var lower = min(max(Int(floor(start * rate)), 0), envelope.count - 1)
        var upper = min(max(Int(ceil(end * rate)), lower + 1), envelope.count)
        // Flux is a difference between two measured bins. At EOF or on a
        // sub-bin tail, include the nearest real neighbor; don't fabricate a
        // zero or drop the measurement. Normal windows remain unchanged.
        if upper - lower < 2 {
            if lower > 0 { lower -= 1 }
            else { upper = min(lower + 2, envelope.count) }
        }
        return spectralFluxDBFS(envelope, range: lower..<upper)
    }

    nonisolated static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        var dot = 0.0
        var leftPower = 0.0
        var rightPower = 0.0
        var squaredDistance = 0.0
        for index in lhs.indices {
            let left = Double(lhs[index])
            let right = Double(rhs[index])
            dot += left * right
            leftPower += left * left
            rightPower += right * right
            squaredDistance += (left - right) * (left - right)
        }
        guard leftPower > 0, rightPower > 0 else { return 0 }
        let cosine = min(max(dot / sqrt(leftPower * rightPower), 0), 1)
        let distanceSimilarity = exp(-2.8 * sqrt(squaredDistance))
        return cosine * 0.35 + distanceSimilarity * 0.65
    }

    private nonisolated static func descriptor(
        _ samples: [RGBWaveformSample],
        range: Range<Int>
    ) -> Descriptor {
        let strideSize = max(1, range.count / 4_096)
        var lows: [Double] = []
        var mids: [Double] = []
        var highs: [Double] = []
        var vocals: [Double] = []
        var magnitudes: [Double] = []
        lows.reserveCapacity(min(range.count, 4_096))
        mids.reserveCapacity(min(range.count, 4_096))
        highs.reserveCapacity(min(range.count, 4_096))
        vocals.reserveCapacity(min(range.count, 4_096))
        magnitudes.reserveCapacity(min(range.count, 4_096))

        var index = range.lowerBound
        while index < range.upperBound {
            let sample = samples[index]
            let low = Double(sample.low)
            let mid = Double(sample.mid)
            let high = Double(sample.high)
            lows.append(low)
            mids.append(mid)
            highs.append(high)
            vocals.append(Double(sample.vocal))
            magnitudes.append(max(low, mid, high))
            index += strideSize
        }

        let lowMean = mean(lows)
        let midMean = mean(mids)
        let highMean = mean(highs)
        let lowStd = standardDeviation(lows, mean: lowMean)
        let midStd = standardDeviation(mids, mean: midMean)
        let highStd = standardDeviation(highs, mean: highMean)
        let magnitudeMean = mean(magnitudes)
        let magnitudeStd = standardDeviation(magnitudes, mean: magnitudeMean)
        let spectralTotal = max(lowMean + midMean + highMean, 0.000_001)
        let bassWeight = lowMean / spectralTotal
        let brightness = highMean / spectralTotal

        var flux = 0.0
        var transientCount = 0
        if magnitudes.count > 1 {
            for sampleIndex in 1..<magnitudes.count {
                let rise = max(magnitudes[sampleIndex] - magnitudes[sampleIndex - 1], 0)
                flux += rise
                if rise > magnitudeStd * 0.55 { transientCount += 1 }
            }
        }
        let rhythmicDensity = Double(transientCount) / Double(max(magnitudes.count - 1, 1))
        let meanFlux = flux / Double(max(magnitudes.count - 1, 1))
        let sorted = magnitudes.sorted()
        let lowPercentile = percentile(sorted, 0.10)
        let highPercentile = percentile(sorted, 0.90)
        let dynamicRange = max(highPercentile - lowPercentile, 0)
        let vocalMean = mean(vocals)
        let vocalOccupancy = Double(vocals.lazy.filter { $0 >= 0.52 }.count)
            / Double(max(vocals.count, 1))
        let vocalPresence = min(max(vocalMean * 0.62 + vocalOccupancy * 0.38, 0), 1)

        let temporalBins = 8
        var energyCurve = Array(repeating: 0.0, count: temporalBins)
        var binCounts = Array(repeating: 0, count: temporalBins)
        for sampleIndex in magnitudes.indices {
            let bin = min(temporalBins - 1, sampleIndex * temporalBins / max(magnitudes.count, 1))
            energyCurve[bin] += magnitudes[sampleIndex]
            binCounts[bin] += 1
        }
        for bin in energyCurve.indices {
            energyCurve[bin] /= Double(max(binCounts[bin], 1))
        }

        var vector: [Double] = [
            lowMean, midMean, highMean,
            lowStd, midStd, highStd,
            (lows.max() ?? 0), (mids.max() ?? 0), (highs.max() ?? 0),
            bassWeight, midMean / spectralTotal, brightness,
            magnitudeMean, magnitudeStd, dynamicRange,
            rhythmicDensity, meanFlux
        ]
        vector.append(contentsOf: energyCurve)
        // Vocal occupancy is valuable for transition safety but should not
        // overpower timbre similarity in the general recommendation vector.
        vector.append(vocalMean * 0.08)
        vector.append(vocalOccupancy * 0.08)
        let power = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        let embedding = vector.map { Float(power > 0 ? $0 / power : 0) }
        return Descriptor(
            embedding: embedding,
            energy: magnitudeMean,
            bassWeight: bassWeight,
            brightness: brightness,
            rhythmicDensity: rhythmicDensity,
            dynamicRange: dynamicRange,
            vocalPresence: vocalPresence
        )
    }

    private nonisolated static func mean(_ values: [Double]) -> Double {
        values.reduce(0, +) / Double(max(values.count, 1))
    }

    private nonisolated static func standardDeviation(_ values: [Double], mean: Double) -> Double {
        sqrt(values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(max(values.count, 1)))
    }

    private nonisolated static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let index = min(max(Int((Double(sorted.count - 1) * fraction).rounded()), 0), sorted.count - 1)
        return sorted[index]
    }

    private nonisolated static func fallbackSections(duration: TimeInterval) -> [PhraseSection] {
        let span = min(max(duration * 0.16, 16), 32)
        return [
            PhraseSection(start: 0, end: min(span, duration), kind: .intro, energy: 0.45),
            PhraseSection(start: max(duration - span, 0), end: duration, kind: .outro, energy: 0.45)
        ]
    }
}
