// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import AVFoundation
import Foundation

struct RGBWaveformSample: Sendable {
    var low: Float = 0
    var mid: Float = 0
    var high: Float = 0
    /// Local learned voice-class evidence (absolute, never track-normalized). This is analysis
    /// metadata rather than a fourth display band.
    var vocal: Float = 0
}

struct TrackAnalysis: Sendable {
    let bpm: Double
    let beatOffset: TimeInterval
    let downbeatOffset: TimeInterval
    let beatGridMap: BeatGridMap
    let duration: TimeInterval
    let rgbWaveform: [RGBWaveformSample]
    /// Un-normalized short-window RMS measurements retained for musical gain
    /// staging. Unlike the display waveform, these preserve the real level
    /// difference between two masters.
    let levelEnvelope: [Float]
    let levelEnvelopeRate: Double
    let confidence: Double
    let musicalKey: MusicalKeyAnalysis?
    var vocalEvidenceAvailable: Bool? = nil
    var vocalWaveformRegions: [VocalWaveformRegion] = []
}

enum TrackAnalysisError: LocalizedError {
    case unsupportedAudio
    case emptyTrack
}

enum TrackAnalyzer {

    private struct BiquadCoefficients {
        let b0: Double, b1: Double, b2: Double, a1: Double, a2: Double

        static func highPass(sampleRate: Double, frequency: Double, q: Double) -> Self {
            let omega = 2 * Double.pi * frequency / sampleRate
            let cosine = cos(omega), alpha = sin(omega) / (2 * q)
            let a0 = 1 + alpha
            return Self(b0: (1 + cosine) / 2 / a0, b1: -(1 + cosine) / a0,
                        b2: (1 + cosine) / 2 / a0, a1: -2 * cosine / a0, a2: (1 - alpha) / a0)
        }

        static func highShelf(sampleRate: Double, frequency: Double, gainDB: Double) -> Self {
            let amplitude = pow(10, gainDB / 40)
            let omega = 2 * Double.pi * frequency / sampleRate
            let cosine = cos(omega), sine = sin(omega)
            let alpha = sine / 2 * sqrt(2)
            let root = 2 * sqrt(amplitude) * alpha
            let a0 = (amplitude + 1) - (amplitude - 1) * cosine + root
            return Self(
                b0: amplitude * ((amplitude + 1) + (amplitude - 1) * cosine + root) / a0,
                b1: -2 * amplitude * ((amplitude - 1) + (amplitude + 1) * cosine) / a0,
                b2: amplitude * ((amplitude + 1) + (amplitude - 1) * cosine - root) / a0,
                a1: 2 * ((amplitude - 1) - (amplitude + 1) * cosine) / a0,
                a2: ((amplitude + 1) - (amplitude - 1) * cosine - root) / a0
            )
        }
    }

    private struct BiquadState {
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        mutating func process(_ input: Double, _ c: BiquadCoefficients) -> Double {
            let output = c.b0 * input + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2
            x2 = x1; x1 = input; y2 = y1; y1 = output
            return output
        }
    }

    /// Builds a compact onset envelope, then finds the strongest periodicity in
    /// the practical DJ range. This keeps analysis quick and entirely local.
    static func analyze(
        url: URL,
        tempoHint: Double? = nil,
        includeKeyAnalysis: Bool = true
    ) throws -> TrackAnalysis {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw TrackAnalysisError.unsupportedAudio
        }

        let sourceFormat = file.processingFormat
        let sampleRate = sourceFormat.sampleRate
        let channels = Int(sourceFormat.channelCount)
        let totalFrames = max(AVAudioFramePosition(1), file.length)
        guard sampleRate.isFinite,
              (1...768_000).contains(sampleRate),
              (1...32).contains(channels),
              file.length > 0 else {
            throw TrackAnalysisError.emptyTrack
        }
        let trackDuration = Double(totalFrames) / sampleRate
        guard trackDuration.isFinite, trackDuration <= LongRecordingPlayback.fullAnalysisLimit else {
            throw TrackAnalysisError.unsupportedAudio
        }

        guard let analysisFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: sourceFormat.channelCount,
            interleaved: false
        ) else {
            throw TrackAnalysisError.unsupportedAudio
        }

        let readSize: AVAudioFrameCount = 16_384
        let hopSize = max(256, Int(sampleRate / 100)) // ~100 energy samples/sec
        let phaseHopSize = max(32, Int(sampleRate / 1_000)) // ~1 ms beat-grid refinement
        // Preserve the resolution used by the shared phrase and onset analysers.
        let rgbWaveformCount = min(262_144, max(32_768, Int(ceil(trackDuration * 480))))
        var rgbWaveform = Array(repeating: RGBWaveformSample(), count: rgbWaveformCount)
        var envelope: [Float] = []
        envelope.reserveCapacity(Int(totalFrames) / hopSize + 1)
        var phaseEnvelope: [Float] = []
        phaseEnvelope.reserveCapacity(Int(totalFrames) / phaseHopSize + 1)
        var lowPhaseEnvelope: [Float] = []
        lowPhaseEnvelope.reserveCapacity(Int(totalFrames) / phaseHopSize + 1)

        var energy: Double = 0
        var hopFrames = 0
        var phaseEnergy: Double = 0
        var lowPhaseEnergy: Double = 0
        var phaseHopFrames = 0
        var absoluteFrame: AVAudioFramePosition = 0
        var lowPass250: Float = 0
        var lowPass4k: Float = 0
        var keyAccumulator = includeKeyAnalysis ? try? MusicalKeyAnalyzer.Accumulator() : nil
        let vocalAccumulator = try? VocalEvidenceAnalyzer.Accumulator(sampleRate: sampleRate)
        let kHighPass = BiquadCoefficients.highPass(sampleRate: sampleRate, frequency: 38, q: 0.50)
        let kShelf = BiquadCoefficients.highShelf(sampleRate: sampleRate, frequency: 1_680, gainDB: 4)
        var kHighPassStates = Array(repeating: BiquadState(), count: channels)
        var kShelfStates = Array(repeating: BiquadState(), count: channels)
        let lowAlpha = Float(1 - exp(-2 * Double.pi * 250 / sampleRate))
        let midAlpha = Float(1 - exp(-2 * Double.pi * 4_000 / sampleRate))

        // `framePosition` is not implemented by every compressed AVAudioFile
        // decoder. Track our successfully decoded frames against the stable
        // file length instead; AVAudioFile can throw rather than return an
        // empty buffer when a PCM file is read once past EOF.
        while absoluteFrame < totalFrames {
            try Task.checkCancellation()
            guard let buffer = AVAudioPCMBuffer(pcmFormat: analysisFormat, frameCapacity: readSize) else {
                throw TrackAnalysisError.unsupportedAudio
            }
            let remaining = totalFrames - absoluteFrame
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(AVAudioFramePosition(readSize), remaining)))
            let frameCount = Int(buffer.frameLength)
            guard frameCount > 0, let channelData = buffer.floatChannelData else { break }
            keyAccumulator?.consume(buffer)
            vocalAccumulator?.consume(buffer)

            for frame in 0..<frameCount {
                var mono: Float = 0
                var kWeightedPower = 0.0
                for channel in 0..<channels {
                    let rawSample = channelData[channel][frame]
                    let sample = rawSample.isFinite ? min(max(rawSample, -8), 8) : 0
                    mono += sample
                    let highPassed = kHighPassStates[channel].process(Double(sample), kHighPass)
                    let weighted = kShelfStates[channel].process(highPassed, kShelf)
                    kWeightedPower += weighted * weighted
                }
                mono /= Float(channels)
                let absoluteIndex = absoluteFrame + AVAudioFramePosition(frame)

                // Two crossover filters split the decoded PCM into stable
                // low, mid, and high display bands without a full-track FFT.
                lowPass250 += lowAlpha * (mono - lowPass250)
                lowPass4k += midAlpha * (mono - lowPass4k)
                let low = abs(lowPass250)
                let mid = abs(lowPass4k - lowPass250)
                let high = abs(mono - lowPass4k)
                let rgbIndex = min(
                    rgbWaveformCount - 1,
                    Int((Double(absoluteIndex) / Double(totalFrames)) * Double(rgbWaveformCount))
                )
                rgbWaveform[rgbIndex].low = max(rgbWaveform[rgbIndex].low, low)
                rgbWaveform[rgbIndex].mid = max(rgbWaveform[rgbIndex].mid, mid)
                rgbWaveform[rgbIndex].high = max(rgbWaveform[rgbIndex].high, high)

                // Preserve stereo programme power for loudness matching. A
                // wide or phase-shifted master must not look artificially
                // quiet just because its channels partially cancel in mono.
                energy += kWeightedPower / Double(channels)
                hopFrames += 1
                if hopFrames == hopSize {
                    envelope.append(Float(sqrt(energy / Double(hopFrames))))
                    energy = 0
                    hopFrames = 0
                }

                phaseEnergy += Double(mono * mono)
                lowPhaseEnergy += Double(low * low)
                phaseHopFrames += 1
                if phaseHopFrames == phaseHopSize {
                    phaseEnvelope.append(Float(sqrt(phaseEnergy / Double(phaseHopFrames))))
                    lowPhaseEnvelope.append(Float(sqrt(lowPhaseEnergy / Double(phaseHopFrames))))
                    phaseEnergy = 0
                    lowPhaseEnergy = 0
                    phaseHopFrames = 0
                }
            }
            absoluteFrame += AVAudioFramePosition(frameCount)
        }

        if hopFrames > 0 {
            envelope.append(Float(sqrt(energy / Double(hopFrames))))
        }
        if phaseHopFrames > 0 {
            phaseEnvelope.append(Float(sqrt(phaseEnergy / Double(phaseHopFrames))))
            lowPhaseEnvelope.append(Float(sqrt(lowPhaseEnergy / Double(phaseHopFrames))))
        }
        guard envelope.count > 32 else { throw TrackAnalysisError.emptyTrack }

        normalizeRGB(&rgbWaveform)
        try Task.checkCancellation()
        let vocalEvidence = vocalAccumulator?.result() ?? (values: [], rate: 2.0)
        VocalEvidenceAnalyzer.apply(vocalEvidence,
            to: &rgbWaveform, duration: trackDuration)
        let onsets = onsetEnvelope(from: envelope)
        let envelopeRate = sampleRate / Double(hopSize)
        let estimate = estimateTempo(onsets: onsets, rate: envelopeRate, tempoHint: tempoHint)
        // Rekordbox has already performed a full-track grid analysis. Treat
        // that BPM as the tempo-family prior when it is available, then use
        // our millisecond transient fit to recover precision and place the
        // local beat/downbeat anchors. The unconstrained autocorrelation can
        // otherwise lock onto a strong 4:3 rhythmic alias (for example 133 →
        // 177 BPM), making two decks display the same BPM while audibly racing.
        let hintedBPM = normalizedTempoHint(tempoHint)
        let coarseBPM = hintedBPM ?? estimate.bpm
        let coarsePhase = hintedBPM.map {
            estimateBeatPhase(onsets: onsets, rate: envelopeRate, bpm: $0)
        } ?? estimate.phase
        let coarseOffset = coarsePhase / envelopeRate
        let phaseRate = sampleRate / Double(phaseHopSize)
        let broadbandPhaseOnsets = BeatAttackEnvelope.make(energy: phaseEnvelope, sampleRate: phaseRate)
        let lowPhaseOnsets = BeatAttackEnvelope.make(energy: lowPhaseEnvelope, sampleRate: phaseRate)
        var phaseOnsets = broadbandPhaseOnsets.indices.map { index in
            // Kick-weighted anchoring rejects loud off-beat hats and claps,
            // while the broadband component keeps non-four-on-the-floor music
            // usable when the low-frequency attack is weak.
            broadbandPhaseOnsets[index] * 0.42 + lowPhaseOnsets[index] * 0.58
        }
        normalize(&phaseOnsets)
        let nearOffset = refineBeatOffset(
            onsets: phaseOnsets,
            rate: phaseRate,
            bpm: coarseBPM,
            coarseOffset: coarseOffset
        )
        let initialOffset = BeatPhaseConsensus.offset(onsets: phaseOnsets, sampleRate: phaseRate,
            bpm: coarseBPM, fallback: nearOffset)
        // The 100 Hz autocorrelation is good at finding the tempo family but
        // its quantization is large enough to drift audibly across a long mix.
        // Refit the period against the 1 ms transient envelope, then place the
        // beat anchor once more using that refined period.
        let refinedBPM = refineTempo(
            onsets: phaseOnsets,
            rate: phaseRate,
            coarseBPM: coarseBPM,
            beatOffset: initialOffset
        )
        var offset = BeatPhaseConsensus.offset(
            onsets: phaseOnsets,
            sampleRate: phaseRate,
            bpm: refinedBPM,
            fallback: initialOffset
        )
        // Robust global solve: a Huber fit of one uniform grid to the detected
        // beats, with an annealed search over period and offset. It is adopted
        // only when it agrees with the transient refit to within 1.5% and its
        // residual is tight, so the piecewise anchors below start from the
        // best single tempo rather than correcting a slightly wrong one.
        var solvedBPM = refinedBPM
        let gridConfidence = estimate.confidence
        try Task.checkCancellation()
        let detectedBeats = GridSolver.detectBeats(onsets: phaseOnsets, rate: phaseRate, bpm: refinedBPM,
                                                   offset: offset, duration: trackDuration)
        if detectedBeats.count >= 16,
           let solution = GridSolver.solveFixed(beats: detectedBeats, onsetFunction: phaseOnsets,
                                                onsetRate: phaseRate, seedBPM: refinedBPM),
           solution.residualMilliseconds < 8, solution.confidence >= 0.6,
           abs(solution.bpm / refinedBPM - 1) < 0.015 {
            solvedBPM = solution.bpm
            let period = 60 / solution.bpm
            offset = solution.firstBeat + ((offset - solution.firstBeat) / period).rounded() * period
        }
        let transientGrid = estimateBeatGridMap(
            onsets: phaseOnsets,
            rate: phaseRate,
            bpm: solvedBPM,
            beatOffset: offset,
            downbeatOffset: offset,
            duration: trackDuration,
            globalConfidence: gridConfidence
        )
        let alignedGrid = BeatAttackRefinement.refine(transientGrid, rgb: rgbWaveform, duration: trackDuration)
        let beatGridMap = MetricalPhaseRecovery.calibrate(alignedGrid, rgb: rgbWaveform, duration: trackDuration)
        let musicalKey = keyAccumulator.flatMap { try? $0.result() }

        return TrackAnalysis(
            bpm: solvedBPM,
            beatOffset: beatGridMap.beatOffset,
            downbeatOffset: beatGridMap.downbeatOffset,
            beatGridMap: beatGridMap,
            duration: trackDuration,
            rgbWaveform: rgbWaveform,
            levelEnvelope: envelope,
            levelEnvelopeRate: sampleRate / Double(hopSize),
            confidence: gridConfidence,
            musicalKey: musicalKey,
            vocalEvidenceAvailable: !vocalEvidence.values.isEmpty,
            vocalWaveformRegions: VocalWaveformRegion.make(samples: rgbWaveform, duration: trackDuration,
                analyzed: !vocalEvidence.values.isEmpty)
        )
    }

    /// Measures onset microtiming in sixteen-beat sections against one global
    /// tempo. Weak sections coast on that global line; local errors never
    /// accumulate or masquerade as multi-percent tempo changes.
    private static func estimateBeatGridMap(
        onsets: [Float],
        rate: Double,
        bpm: Double,
        beatOffset: TimeInterval,
        downbeatOffset: TimeInterval,
        duration: TimeInterval,
        globalConfidence: Double
    ) -> BeatGridMap {
        let nominalPeriod = rate * 60 / max(bpm, 1)
        let maximumBeat = max(1, Int(floor(max(duration - beatOffset, 0) * bpm / 60)))
        let downbeatIndex = max(0, Int(((downbeatOffset - beatOffset) * bpm / 60).rounded()))
        guard onsets.count > 8, rate > 0, nominalPeriod > 1 else {
            return BeatGridMap(
                nominalBPM: bpm,
                downbeatBeatIndex: downbeatIndex,
                anchors: [
                    BeatGridAnchor(beat: 0, time: max(beatOffset, 0), confidence: globalConfidence),
                    BeatGridAnchor(
                        beat: maximumBeat,
                        time: min(beatOffset + Double(maximumBeat) * 60 / bpm, duration),
                        confidence: globalConfidence * 0.5
                    )
                ],
                confidence: globalConfidence * 0.65
            )
        }

        struct FitPoint {
            let beat: Double
            let position: Double
            let strength: Double
        }

        func strongestPeak(near position: Double, radius: Int) -> (Double, Double)? {
            let center = Int(position.rounded())
            let lower = max(center - radius, 1)
            let upper = min(center + radius, onsets.count - 2)
            guard lower <= upper else { return nil }
            var best = lower
            if lower < upper {
                for index in (lower + 1)...upper where onsets[index] > onsets[best] {
                    best = index
                }
            }
            let strength = Double(onsets[best])
            guard strength >= 0.018 else { return nil }
            let left = Double(onsets[best - 1])
            let middle = Double(onsets[best])
            let right = Double(onsets[best + 1])
            let denominator = left - 2 * middle + right
            let fraction = abs(denominator) > 0.000_000_1
                ? min(max(0.5 * (left - right) / denominator, -0.5), 0.5)
                : 0
            return (Double(best) + fraction, strength)
        }

        func fitLine(_ points: [FitPoint]) -> (intercept: Double, period: Double, residual: Double)? {
            guard points.count >= 5 else { return nil }
            let weightSum = points.reduce(0) { $0 + 0.04 + $1.strength * $1.strength }
            guard weightSum > 0 else { return nil }
            let meanBeat = points.reduce(0) {
                $0 + $1.beat * (0.04 + $1.strength * $1.strength)
            } / weightSum
            let meanPosition = points.reduce(0) {
                $0 + $1.position * (0.04 + $1.strength * $1.strength)
            } / weightSum
            let denominator = points.reduce(0) {
                let weight = 0.04 + $1.strength * $1.strength
                return $0 + weight * ($1.beat - meanBeat) * ($1.beat - meanBeat)
            }
            guard denominator > 0 else { return nil }
            let period = points.reduce(0) {
                let weight = 0.04 + $1.strength * $1.strength
                return $0 + weight * ($1.beat - meanBeat) * ($1.position - meanPosition)
            } / denominator
            let intercept = meanPosition - period * meanBeat
            let residual = points.reduce(0) {
                $0 + abs($1.position - (intercept + $1.beat * period))
            } / Double(points.count)
            return (intercept, period, residual)
        }

        // Ordinary DJ tracks retain four-bar anchors. Very long recordings
        // widen that interval on bar boundaries so one malicious/two-hour
        // input cannot inflate the persistent analysis store without bound.
        let minimumSectionBeats = 16
        let boundedSectionBeats = Int(ceil(Double(maximumBeat) / 512 / 4)) * 4
        let sectionBeats = max(minimumSectionBeats, boundedSectionBeats)
        let peakRadius = max(3, Int(min(nominalPeriod * 0.17, rate * 0.080).rounded()))
        var anchors = [BeatGridAnchor(
            beat: 0,
            time: max(beatOffset, 0),
            confidence: globalConfidence
        )]
        var sectionStartBeat = 0
        let globalOrigin = beatOffset * rate
        var sectionConfidences: [Double] = []

        while sectionStartBeat < maximumBeat {
            let sectionEndBeat = min(sectionStartBeat + sectionBeats, maximumBeat)
            var points: [FitPoint] = []
            for beat in sectionStartBeat...sectionEndBeat {
                let predicted = globalOrigin + Double(beat) * nominalPeriod
                if let peak = strongestPeak(near: predicted, radius: peakRadius) {
                    points.append(FitPoint(beat: Double(beat), position: peak.0, strength: peak.1))
                }
            }

            let nominalNext = globalOrigin + Double(sectionEndBeat) * nominalPeriod
            var nextPosition = nominalNext
            var sectionConfidence = globalConfidence * 0.28
            if let initialFit = fitLine(points),
               initialFit.period >= nominalPeriod * 0.97,
               initialFit.period <= nominalPeriod * 1.03 {
                let inlierLimit = max(3, rate * 0.025)
                let inliers = points.filter {
                    abs($0.position - (initialFit.intercept + $0.beat * initialFit.period)) <= inlierLimit
                }
                let fit = fitLine(inliers) ?? initialFit
                let coverage = Double(inliers.count) / Double(sectionEndBeat - sectionStartBeat + 1)
                let residualScore = exp(-fit.residual / max(rate * 0.012, 1))
                let strength = inliers.isEmpty
                    ? 0
                    : inliers.reduce(0) { $0 + min($1.strength, 1) } / Double(inliers.count)
                sectionConfidence = min(max(coverage * 0.55 + residualScore * 0.25 + strength * 0.20, 0), 1)
                let fittedEnd = fit.intercept + Double(sectionEndBeat) * fit.period
                // A section is measured against the GLOBAL fitted line. v1
                // seeded it from the last section's period and endpoint, so
                // weak/transient sections could steer 126 BPM toward 124/130.
                // Onset microtiming is bounded to 8 ms and never accumulates.
                let correctionLimit = rate * 0.008
                if coverage >= 0.5, residualScore >= 0.5 {
                    nextPosition += min(max(fittedEnd - nominalNext, -correctionLimit), correctionLimit)
                }
            }

            // A short final section must not turn an 8 ms correction back
            // into a multi-percent rate change over just one beat.
            if let previous = anchors.last {
                let previousNominal = globalOrigin + Double(previous.beat) * nominalPeriod
                let previousCorrection = previous.time * rate - previousNominal
                let permittedChange = Double(sectionEndBeat - previous.beat) * nominalPeriod * 0.0025
                let correction = min(max(nextPosition - nominalNext,
                                         previousCorrection - permittedChange), previousCorrection + permittedChange)
                nextPosition = nominalNext + correction
            }
            // Clamping a corrected final anchor back to the file end shortens
            // its span; over a one-beat tail that reads as a percent-scale
            // tempo change and fails the grid's plausibility test. A short
            // tail past the file end is left to extrapolation instead.
            let anchorTime = max(nextPosition / rate, anchors.last?.time ?? 0)
            let shortTail = sectionEndBeat == maximumBeat && sectionEndBeat - sectionStartBeat < sectionBeats
            if anchorTime > duration, shortTail, anchors.count >= 2 { break }
            anchors.append(BeatGridAnchor(
                beat: sectionEndBeat,
                time: min(anchorTime, duration),
                confidence: sectionConfidence
            ))
            sectionConfidences.append(sectionConfidence)
            sectionStartBeat = sectionEndBeat
        }

        let localConfidence = sectionConfidences.isEmpty
            ? globalConfidence * 0.5
            : sectionConfidences.reduce(0, +) / Double(sectionConfidences.count)
        return BeatGridMap(
            nominalBPM: bpm,
            downbeatBeatIndex: downbeatIndex,
            anchors: anchors,
            confidence: min(max(globalConfidence * 0.45 + localConfidence * 0.55, 0), 1)
        )
    }

    private static func onsetEnvelope(from energy: [Float]) -> [Float] {
        var smoothed = energy
        if energy.count > 4 {
            for i in 2..<(energy.count - 2) {
                smoothed[i] = (energy[i - 2] + 2 * energy[i - 1] + 3 * energy[i] + 2 * energy[i + 1] + energy[i + 2]) / 9
            }
        }

        var onsets = Array(repeating: Float(0), count: smoothed.count)
        for i in 8..<smoothed.count {
            let localFloor = smoothed[(i - 8)..<i].reduce(Float(0), +) / 8
            onsets[i] = max(0, smoothed[i] - localFloor * 1.08)
        }
        normalize(&onsets)
        return onsets
    }

    private static func estimateTempo(
        onsets: [Float],
        rate: Double,
        tempoHint: Double?
    ) -> (bpm: Double, phase: Double, confidence: Double) {
        let minimumBPM = 70.0
        let maximumBPM = 180.0
        let minLag = max(1, Int(rate * 60 / maximumBPM))
        let maxLag = min(onsets.count / 2, Int(rate * 60 / minimumBPM))
        var scores: [(lag: Int, score: Double)] = []
        var correlations: [Int: Double] = [:]
        func correlation(_ lag: Int) -> Double {
            if let cached = correlations[lag] { return cached }
            guard lag > 0, lag < onsets.count / 2 else { return 0 }
            var numerator = 0.0, leftEnergy = 0.0, rightEnergy = 0.0
            for i in lag..<onsets.count {
                let a = Double(onsets[i]), b = Double(onsets[i - lag])
                numerator += a * b; leftEnergy += a * a; rightEnergy += b * b
            }
            let value = numerator / max(0.000_001, sqrt(leftEnergy * rightEnergy))
            correlations[lag] = value
            return value
        }

        if minLag <= maxLag {
            for lag in minLag...maxLag {
                let normalized = correlation(lag)
                let bpm = rate * 60 / Double(lag)
                let centerBias = 1 - min(abs(bpm - 122) / 300, 0.12)
                let hintBias: Double
                if let hint = normalizedTempoHint(tempoHint), hint > 0 {
                    let relativeError = abs(bpm - hint) / hint
                    // Rekordbox metadata is useful for rejecting half/double
                    // tempo aliases, but the audio still determines the grid.
                    hintBias = 1 + max(0, 1 - relativeError / 0.06) * 0.08
                } else {
                    hintBias = 1
                }
                scores.append((lag, normalized * centerBias * hintBias))
            }
        }

        let ranked = scores.sorted { $0.score > $1.score }
        let best = ranked.first ?? (lag: max(1, Int(rate * 0.5)), score: 0)
        // Check rival metrical families even outside the BPM selection range.
        // This changes confidence, not the selected tempo or existing grids.
        for ratio in [0.5, 0.75, 4.0 / 3.0, 2.0] {
            let lag = Int((Double(best.lag) * ratio).rounded())
            for candidate in max(lag - 1, 1)...max(lag + 1, 1) { _ = correlation(candidate) }
        }

        // Parabolic interpolation reduces integer-hop quantization in the BPM display.
        var refinedLag = Double(best.lag)
        if let index = scores.firstIndex(where: { $0.lag == best.lag }), index > 0, index < scores.count - 1 {
            let left = scores[index - 1].score
            let center = scores[index].score
            let right = scores[index + 1].score
            let denominator = left - 2 * center + right
            if abs(denominator) > 0.000_001 {
                refinedLag += 0.5 * (left - right) / denominator
            }
        }

        let phaseBins = max(1, best.lag)
        var phaseScores = Array(repeating: 0.0, count: phaseBins)
        for (index, onset) in onsets.enumerated() {
            phaseScores[index % phaseBins] += Double(onset * onset)
        }
        let phase = Double(phaseScores.enumerated().max(by: { $0.element < $1.element })?.offset ?? 0)
        let bpm = min(max(rate * 60 / refinedLag, minimumBPM), maximumBPM)
        let confidence = TempoFamilyConfidence.evaluate(winningLag: Double(best.lag), rate: rate,
            correlations: correlations, hint: normalizedTempoHint(tempoHint))
        return (bpm, phase, confidence)
    }

    private static func normalizedTempoHint(_ hint: Double?) -> Double? {
        guard var hint, hint.isFinite, hint > 0 else { return nil }
        while hint < 70 { hint *= 2 }
        while hint > 180 { hint /= 2 }
        return hint
    }

    private static func estimateBeatPhase(
        onsets: [Float],
        rate: Double,
        bpm: Double
    ) -> Double {
        guard !onsets.isEmpty, rate > 0, bpm > 0 else { return 0 }
        let phaseBins = max(1, Int((rate * 60 / bpm).rounded()))
        var phaseScores = Array(repeating: 0.0, count: phaseBins)
        for (index, onset) in onsets.enumerated() {
            phaseScores[index % phaseBins] += Double(onset * onset)
        }
        return Double(phaseScores.enumerated().max(by: { $0.element < $1.element })?.offset ?? 0)
    }

    /// Refines an integer-hop tempo estimate by fitting a line through actual
    /// transient peaks on the high-resolution envelope. Expanding the fit in
    /// stages avoids accumulating enough coarse-grid error to latch onto a
    /// neighbouring beat, while the long baseline removes audible BPM drift.
    private static func refineTempo(
        onsets: [Float],
        rate: Double,
        coarseBPM: Double,
        beatOffset: TimeInterval
    ) -> Double {
        guard onsets.count > 64, rate > 0, coarseBPM > 0 else { return coarseBPM }
        let coarsePeriod = rate * 60 / coarseBPM
        var period = coarsePeriod
        var anchor = beatOffset * rate

        func peak(near position: Double, radius: Int) -> (position: Double, strength: Double)? {
            let center = Int(position.rounded())
            let lower = max(center - radius, 1)
            let upper = min(center + radius, onsets.count - 2)
            guard lower <= upper else { return nil }
            var best = lower
            if lower < upper {
                for index in (lower + 1)...upper where onsets[index] > onsets[best] { best = index }
            }
            let strength = Double(onsets[best])
            guard strength > 0.015 else { return nil }
            let left = Double(onsets[best - 1])
            let middle = Double(onsets[best])
            let right = Double(onsets[best + 1])
            let denominator = left - 2 * middle + right
            let fraction = abs(denominator) > 0.000_000_1
                ? min(max(0.5 * (left - right) / denominator, -0.5), 0.5)
                : 0
            return (Double(best) + fraction, strength)
        }

        func fittedLine(_ points: [(beat: Double, position: Double, weight: Double)]) -> (anchor: Double, period: Double)? {
            guard points.count >= 8 else { return nil }
            let weightSum = points.reduce(0) { $0 + $1.weight }
            guard weightSum > 0 else { return nil }
            let meanBeat = points.reduce(0) { $0 + $1.beat * $1.weight } / weightSum
            let meanPosition = points.reduce(0) { $0 + $1.position * $1.weight } / weightSum
            let denominator = points.reduce(0) {
                $0 + $1.weight * ($1.beat - meanBeat) * ($1.beat - meanBeat)
            }
            guard denominator > 0 else { return nil }
            let slope = points.reduce(0) {
                $0 + $1.weight * ($1.beat - meanBeat) * ($1.position - meanPosition)
            } / denominator
            return (meanPosition - slope * meanBeat, slope)
        }

        for requestedBeats in [32, 128, 384, 1_024, 4_096] {
            let availableBeats = max(0, Int((Double(onsets.count - 1) - anchor) / max(period, 1)) + 1)
            let beatCount = min(requestedBeats, availableBeats)
            guard beatCount >= 8 else { break }
            let radius = max(3, Int(min(period * 0.16, rate * 0.085).rounded()))
            var points: [(beat: Double, position: Double, weight: Double)] = []
            points.reserveCapacity(beatCount)
            for beat in 0..<beatCount {
                let predicted = anchor + Double(beat) * period
                if let found = peak(near: predicted, radius: radius) {
                    points.append((Double(beat), found.position, 0.05 + found.strength * found.strength))
                }
            }
            guard let fit = fittedLine(points), fit.period.isFinite,
                  fit.period >= coarsePeriod * 0.982,
                  fit.period <= coarsePeriod * 1.018 else { break }

            // A second robust fit rejects fills and weak non-grid transients.
            let residualLimit = max(3, rate * 0.018)
            let inliers = points.filter {
                abs($0.position - (fit.anchor + $0.beat * fit.period)) <= residualLimit
            }
            if inliers.count >= max(8, points.count / 3),
               let robust = fittedLine(inliers), robust.period.isFinite,
               robust.period >= coarsePeriod * 0.982,
               robust.period <= coarsePeriod * 1.018 {
                anchor = robust.anchor
                period = robust.period
            }
        }

        let refined = rate * 60 / period
        guard refined.isFinite else { return coarseBPM }
        return min(max(BeatTempoConsensus.refine(onsets: onsets, sampleRate: rate,
                                                bpm: refined, beatOffset: beatOffset), 70), 180)
    }

    private static func refineBeatOffset(
        onsets: [Float],
        rate: Double,
        bpm: Double,
        coarseOffset: TimeInterval
    ) -> TimeInterval {
        guard onsets.count > 32, rate > 0, bpm > 0 else { return coarseOffset }
        let period = rate * 60 / bpm
        let coarsePhase = (coarseOffset * rate).truncatingRemainder(dividingBy: period)

        func wrapped(_ value: Double) -> Double {
            let remainder = value.truncatingRemainder(dividingBy: period)
            return remainder >= 0 ? remainder : remainder + period
        }

        func onset(at position: Double) -> Double {
            let lower = min(onsets.count - 1, max(0, Int(floor(position))))
            let upper = min(onsets.count - 1, lower + 1)
            let fraction = position - Double(lower)
            return Double(onsets[lower]) * (1 - fraction) + Double(onsets[upper]) * fraction
        }

        func score(phase: Double) -> Double {
            var position = wrapped(phase)
            var total = 0.0
            var count = 0
            // The coarse BPM can accumulate phase error later in the track;
            // use an early, bounded window to identify the beat anchor before
            // the long-baseline tempo fit below.
            while position < Double(onsets.count), count < 64 {
                let value = onset(at: position)
                total += value * value
                count += 1
                position += period
            }
            return count > 0 ? total / Double(count) : 0
        }

        var candidates: [(phase: Double, score: Double)] = []
        let phaseBinCount = max(1, Int(ceil(period)))
        candidates.reserveCapacity(phaseBinCount)
        for phaseBin in 0..<phaseBinCount {
            let phase = wrapped(Double(phaseBin))
            candidates.append((phase, score(phase: phase)))
        }
        guard let bestIndex = candidates.indices.max(by: { candidates[$0].score < candidates[$1].score }) else {
            return coarseOffset
        }

        var refinedPhase = candidates[bestIndex].phase
        if bestIndex > candidates.startIndex, bestIndex < candidates.index(before: candidates.endIndex) {
            let left = candidates[bestIndex - 1].score
            let center = candidates[bestIndex].score
            let right = candidates[bestIndex + 1].score
            let denominator = left - 2 * center + right
            if abs(denominator) > 0.000_000_1 {
                refinedPhase = wrapped(refinedPhase + 0.5 * (left - right) / denominator)
            }
        }
        // Prefer the equivalent beat occurrence nearest the coarse anchor so
        // a full-period search cannot make the saved cue jump a whole beat.
        var equivalentPhase = refinedPhase
        while equivalentPhase - coarsePhase > period / 2 { equivalentPhase -= period }
        while equivalentPhase - coarsePhase < -period / 2 { equivalentPhase += period }
        return wrapped(equivalentPhase) / rate
    }

    private static func normalize(_ values: inout [Float]) {
        let peak = values.max() ?? 0
        guard peak > 0.000_001 else { return }
        for index in values.indices {
            values[index] = min(1, values[index] / peak)
        }
    }

    private static func normalizeRGB(_ values: inout [RGBWaveformSample]) {
        // Normalize each display band against its own near-peak reference.
        // The previous sublinear curve lifted almost every bin toward one and
        // visually ironed out the attacks. A small gate plus superlinear curve
        // retains spectral colour while making real transients stand forward.
        let lowReference = max(percentile(values.map(\.low).sorted(), fraction: 0.995), 0.000_001)
        let midReference = max(percentile(values.map(\.mid).sorted(), fraction: 0.995), 0.000_001)
        let highReference = max(percentile(values.map(\.high).sorted(), fraction: 0.995), 0.000_001)

        func displayCurve(_ value: Float, reference: Float) -> Float {
            let normalized = min(max(value / reference, 0), 1.35)
            let gated = max((normalized - 0.012) / 0.988, 0)
            return min(1, pow(gated, 1.18))
        }
        for index in values.indices {
            values[index].low = displayCurve(values[index].low, reference: lowReference)
            values[index].mid = displayCurve(values[index].mid, reference: midReference)
            values[index].high = displayCurve(values[index].high, reference: highReference)
        }
    }

    private static func percentile(_ sorted: [Float], fraction: Double) -> Float {
        guard !sorted.isEmpty else { return 0 }
        let index = min(
            max(Int((Double(sorted.count - 1) * fraction).rounded()), 0),
            sorted.count - 1
        )
        return sorted[index]
    }
}
