// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

struct MagicMixBassFrame: Equatable, Sendable {
    let outgoingLow: Float
    let incomingLow: Float
}

struct MagicMixGainFrame: Equatable, Sendable {
    let outgoing: Float
    let incoming: Float
}

struct MagicMixExitWindow: Equatable, Sendable {
    let releaseStart: Double
    let releaseEnd: Double
    let soloStart: Double
}

/// A performed drop transition is more than a symmetric crossover. The old
/// record retains low-frequency authority into the boundary, the incoming
/// record is pulled back for anticipation, then lands above neutral briefly.
struct MagicMixDropImpactFrame: Equatable, Sendable {
    let outgoingLow: Float
    let incomingLow: Float
    let incomingGainScale: Float
    let outgoingMidTrimDB: Float
    let outgoingHighTrimDB: Float
    let incomingMidBoostDB: Float
    let incomingHighBoostDB: Float
}

/// A compact description of how forceful a phrase feels. The optional absolute
/// measurements prevent unlike masters from both appearing to have energy 1.0
/// merely because their display waveforms were normalized independently.
struct MagicMixHeatSnapshot: Equatable, Sendable {
    let energy: Double
    let rhythmicDensity: Double
    let bassWeight: Double
    let brightness: Double
    let loudnessDBFS: Double?
    let spectralFluxDBFS: Double?

    init(
        energy: Double,
        rhythmicDensity: Double,
        bassWeight: Double,
        brightness: Double,
        loudnessDBFS: Double? = nil,
        spectralFluxDBFS: Double? = nil
    ) {
        self.energy = energy
        self.rhythmicDensity = rhythmicDensity
        self.bassWeight = bassWeight
        self.brightness = brightness
        self.loudnessDBFS = loudnessDBFS
        self.spectralFluxDBFS = spectralFluxDBFS
    }
}

/// One locally measured slice from each record plus the mixer state that would
/// be applied there.  Magic Mix uses these lightweight frames to audition the
/// *combined* overlap before it commits to a cue pair.  They intentionally use
/// cached analysis rather than touching the live audio graph.
struct MagicMixAuditionSlice: Equatable, Sendable {
    let energy: Double
    let bassWeight: Double
    let brightness: Double
    let rhythmicDensity: Double
    let vocalPresence: Double
    /// Un-normalized local programme level. Older synthetic test slices can
    /// omit this and retain the previous normalized-energy behaviour.
    let loudnessDBFS: Double?

    init(
        energy: Double,
        bassWeight: Double,
        brightness: Double,
        rhythmicDensity: Double,
        vocalPresence: Double,
        loudnessDBFS: Double? = nil
    ) {
        self.energy = energy
        self.bassWeight = bassWeight
        self.brightness = brightness
        self.rhythmicDensity = rhythmicDensity
        self.vocalPresence = vocalPresence
        self.loudnessDBFS = loudnessDBFS
    }
}

struct MagicMixAuditionFrame: Equatable, Sendable {
    let progress: Double
    let outgoing: MagicMixAuditionSlice
    let incoming: MagicMixAuditionSlice
    let outgoingGain: Float
    let incomingGain: Float
    let outgoingReferenceGain: Float
    let incomingReferenceGain: Float
    let outgoingLowDB: Float
    let incomingLowDB: Float
    let outgoingMidDB: Float
    let incomingMidDB: Float
    let outgoingHighDB: Float
    let incomingHighDB: Float
    /// Build 327: the low-end sum the choreography intends at this moment,
    /// relative to one owner at unity (1 = full). A planned breath or a held
    /// incoming low is measured against this, not against unity, so the
    /// audition scores what the records do, not what the plan asked for.
    var plannedLowExpectation: Double = 1
    /// Build 328: the incoming record's whole-track bass weight, so a section
    /// counts as bass-heavy relative to its own record (a drop against its
    /// verses), not against an absolute figure every techno record exceeds.
    var incomingTrackBassWeight: Double? = nil

    init(
        progress: Double,
        outgoing: MagicMixAuditionSlice,
        incoming: MagicMixAuditionSlice,
        outgoingGain: Float,
        incomingGain: Float,
        outgoingReferenceGain: Float = 1,
        incomingReferenceGain: Float = 1,
        outgoingLowDB: Float,
        incomingLowDB: Float,
        outgoingMidDB: Float,
        incomingMidDB: Float,
        outgoingHighDB: Float,
        incomingHighDB: Float
    ) {
        self.progress = progress
        self.outgoing = outgoing
        self.incoming = incoming
        self.outgoingGain = outgoingGain
        self.incomingGain = incomingGain
        self.outgoingReferenceGain = outgoingReferenceGain
        self.incomingReferenceGain = incomingReferenceGain
        self.outgoingLowDB = outgoingLowDB
        self.incomingLowDB = incomingLowDB
        self.outgoingMidDB = outgoingMidDB
        self.incomingMidDB = incomingMidDB
        self.outgoingHighDB = outgoingHighDB
        self.incomingHighDB = incomingHighDB
    }
}

struct MagicMixAuditionResult: Equatable, Sendable {
    let score: Double
    let energyContinuity: Double
    let bassContinuity: Double
    let vocalSafety: Double
    let maskingSafety: Double
    let headroomSafety: Double
    let rhythmicClarity: Double
    let directionFit: Double
    let minimumEnergyRatio: Double
    let minimumBassRatio: Double
    let peakLoadRatio: Double
    let peakVocalCollision: Double
    /// Build 328: mean pre-handoff exposure of a bass-heavy incoming section
    /// under a still-full outgoing (0…1). Scored by the placement, not here.
    var preHandoffBassExposure: Double = 0

    /// Hard floors stop a good average from hiding one very audible hole,
    /// bass disappearance, vocal pile-up, or overload at the handoff.
    var isViable: Bool { MixAcceptancePolicy.accepts(self) }
}

enum MagicMixAutomationMath {

    /// Matches the destination's real programme level to the current source
    /// without turning Magic Mix into a normalization effect. Most of the
    /// measured difference is corrected, energy direction contributes only a
    /// subtle bias, and the result is bounded to the useful channel-gain range.
    nonisolated static func loudnessMatchedGain(
        outgoingLoudnessDBFS: Double?,
        incomingLoudnessDBFS: Double?,
        outgoingGain: Float,
        incomingBaseGain: Float,
        energyIntent: MagicMixEnergy
    ) -> Float {
        let base = min(max(incomingBaseGain, 0.62), 1.08)
        guard let outgoingLoudnessDBFS,
              let incomingLoudnessDBFS,
              outgoingLoudnessDBFS.isFinite,
              incomingLoudnessDBFS.isFinite else { return base }

        func amplitudeDB(_ value: Float) -> Double {
            20 * log10(Double(max(value, 0.01)))
        }
        let intentionBias: Double = switch energyIntent {
        case .heat, .doubleHeat: 0.55
        case .neutral: 0
        case .cool: -0.40
        }
        let sourceLevel = outgoingLoudnessDBFS + amplitudeDB(outgoingGain)
        let destinationLevel = incomingLoudnessDBFS + amplitudeDB(base)
        let correctionDB = min(
            max((sourceLevel - destinationLevel) * 0.78 + intentionBias, -9.0),
            4.5
        )
        let matched = Double(base) * pow(10, correctionDB / 20)
        // The old 0.62 floor prevented attenuation of a hot record beside a
        // quiet one, leaving the live sum monitor to fight the mismatch.
        // Keep the boost ceiling; gain matching is not limiter-driven leveling.
        return Float(min(max(matched, 0.25), 1.08))
    }

    /// Predicts what the proposed overlap will feel like after its gain and EQ
    /// choreography, rather than scoring two isolated phrase labels.  Energy is
    /// decomposed into RMS-like low/mid/high components; the two records are
    /// combined as uncorrelated programme material.  This cannot replace a
    /// real PCM audition, but it cheaply rejects large planning failures before
    /// the serialized decoder/render stage: a hole between records, two full
    /// bass lines, masked transients, vocal-on-vocal, or a summed peak with no
    /// headroom.
    nonisolated static func auditionTransition(
        frames: [MagicMixAuditionFrame],
        handoff: Double,
        energyIntent: MagicMixEnergy,
        gridConfidence: Double = 1,
        barFraction: Double? = nil
    ) -> MagicMixAuditionResult {
        guard !frames.isEmpty else {
            return MagicMixAuditionResult(
                score: 0,
                energyContinuity: 0,
                bassContinuity: 0,
                vocalSafety: 0,
                maskingSafety: 0,
                headroomSafety: 0,
                rhythmicClarity: 0,
                directionFit: 0,
                minimumEnergyRatio: 0,
                minimumBassRatio: 0,
                peakLoadRatio: .infinity,
                peakVocalCollision: 1
            )
        }

        func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
        func amplitude(_ decibels: Float) -> Double {
            pow(10, Double(decibels) / 20)
        }
        func weights(_ slice: MagicMixAuditionSlice) -> (low: Double, mid: Double, high: Double) {
            var low = clamp(slice.bassWeight)
            var high = clamp(slice.brightness)
            // Analyzer bands can overlap slightly. Reserve some body rather
            // than allowing low+high estimates to erase the entire midrange.
            if low + high > 0.92 {
                let scale = 0.92 / max(low + high, 0.000_001)
                low *= scale
                high *= scale
            }
            return (low, max(1 - low - high, 0.08), high)
        }
        func bands(
            _ slice: MagicMixAuditionSlice,
            gain: Float,
            lowDB: Float,
            midDB: Float,
            highDB: Float
        ) -> (low: Double, mid: Double, high: Double) {
            // Display/intelligence energy is normalized independently per
            // track. Restore the measured level relationship for the virtual
            // overlap, using -18 dBFS as an arbitrary common reference (it
            // cancels in every ratio).
            let programmeScale = slice.loudnessDBFS.map {
                min(max(pow(10, ($0 + 18) / 20), 0.25), 4)
            } ?? 1
            let value = max(slice.energy, 0.025) * programmeScale * Double(max(gain, 0))
            let weight = weights(slice)
            return (
                value * sqrt(weight.low) * amplitude(lowDB),
                value * sqrt(weight.mid) * amplitude(midDB),
                value * sqrt(weight.high) * amplitude(highDB)
            )
        }
        func rms(_ value: (low: Double, mid: Double, high: Double)) -> Double {
            sqrt(value.low * value.low + value.mid * value.mid + value.high * value.high)
        }
        func overlap(_ lhs: Double, _ rhs: Double) -> Double {
            guard lhs + rhs > 0.000_001 else { return 0 }
            return 2 * min(lhs, rhs) / (lhs + rhs)
        }

        var continuityShortfall = 0.0
        var bassShortfall = 0.0
        var masking = 0.0
        var vocalCollision = 0.0
        var rhythmicMasking = 0.0
        var headroomExcess = 0.0
        var minimumEnergyRatio = Double.greatestFiniteMagnitude
        var minimumBassRatio = Double.greatestFiniteMagnitude
        var peakLoadRatio = 0.0
        var peakVocalCollision = 0.0
        var earlyIntensity = 0.0
        var earlyWeight = 0.0
        var lateIntensity = 0.0
        var lateWeight = 0.0
        var preHandoffExposure = 0.0
        var preHandoffFrames = 0.0

        // A plan may leave the room below the low-band expectation for at
        // most the bounded choreography allowance; a longer planned-empty run is not trusted and its frames
        // are judged against a full low end. `barFraction` is one bar as a
        // fraction of the transition; without it a bar is taken as 1/16.
        let frameStep = frames.count > 1 ? max(frames[1].progress - frames[0].progress, 0.000_001) : 1
        let emptyAllowance = (barFraction ?? 1.0 / 16) * plannedEmptyLowAllowanceBars + frameStep * 0.5
        var trustedExpectation = frames.map(\.plannedLowExpectation)
        var runStart = 0
        for index in 0...frames.count {
            let empty = index < frames.count && frames[index].plannedLowExpectation < plannedEmptyLowExpectation
            if !empty {
                if index > runStart, Double(index - runStart) * frameStep > emptyAllowance {
                    for held in runStart..<index { trustedExpectation[held] = 1 }
                }
                runStart = index + 1
            }
        }

        for (frameIndex, frame) in frames.enumerated() {
            let outgoing = bands(
                frame.outgoing,
                gain: frame.outgoingGain,
                lowDB: frame.outgoingLowDB,
                midDB: frame.outgoingMidDB,
                highDB: frame.outgoingHighDB
            )
            let incoming = bands(
                frame.incoming,
                gain: frame.incomingGain,
                lowDB: frame.incomingLowDB,
                midDB: frame.incomingMidDB,
                highDB: frame.incomingHighDB
            )
            let owner = frame.progress < handoff
                ? bands(
                    frame.outgoing,
                    gain: frame.outgoingReferenceGain,
                    lowDB: 0,
                    midDB: 0,
                    highDB: 0
                )
                : bands(
                    frame.incoming,
                    gain: frame.incomingReferenceGain,
                    lowDB: 0,
                    midDB: 0,
                    highDB: 0
                )
            let ownerEnergy = max(rms(owner), 0.000_001)
            let ownerBass = max(owner.low, ownerEnergy * 0.08)
            // The low band is judged against the plan (build 327/330). A
            // planned dip, such as the half-bar crossing of a swap, scales the
            // measured low back up to what a full low end would read. A
            // planned empty room, the two beats of a breath at the 7 o'clock
            // whisper, is below `plannedEmptyLowExpectation`: there is nothing
            // to judge there, so the owner's own low stands in and the frame
            // carries no bass or energy shortfall. A record's own bass drop is
            // not planned and still counts.
            let plannedLow = trustedExpectation[frameIndex]
            let measuredLow = hypot(outgoing.low, incoming.low)
            let mixed = (
                low: plannedLow >= plannedEmptyLowExpectation ? measuredLow / plannedLow : max(measuredLow, ownerBass),
                mid: hypot(outgoing.mid, incoming.mid),
                high: hypot(outgoing.high, incoming.high)
            )
            if frame.progress < handoff {
                // Build 328: a bass-heavy incoming section playing under a
                // still-full outgoing before the handoff. Level of the
                // incoming low relative to its own unity, times how present
                // the outgoing low still is, times how bass-heavy the
                // incoming's material is (a drop, not a verse or breakdown).
                let incomingUnity = bands(frame.incoming, gain: frame.incomingReferenceGain, lowDB: 0, midDB: 0, highDB: 0).low
                // The isolator floor (−24 dB, 0.063) is silence for this purpose.
                let incomingLevel = incomingUnity > 0.000_001 ? clamp((incoming.low / incomingUnity - 0.1) / 0.9) : 0
                let outgoingPresence = clamp(outgoing.low / ownerBass)
                let baseline = frame.incomingTrackBassWeight.map(clamp) ?? 0.45
                let heavy = clamp((clamp(frame.incoming.bassWeight) - baseline - 0.05) / 0.20)
                preHandoffExposure += incomingLevel * outgoingPresence * heavy
                preHandoffFrames += 1
            }
            let mixedEnergy = rms(mixed)
            let energyRatio = mixedEnergy / ownerEnergy
            let bassRatio = mixed.low / ownerBass
            minimumEnergyRatio = min(minimumEnergyRatio, energyRatio)
            minimumBassRatio = min(minimumBassRatio, bassRatio)
            peakLoadRatio = max(peakLoadRatio, energyRatio)
            continuityShortfall += pow(max(0.94 - energyRatio, 0), 1.25)
            bassShortfall += pow(max(0.88 - bassRatio, 0), 1.20)
            headroomExcess += pow(max(energyRatio - 1.18, 0), 1.15)

            let totalBandEnergy = max(mixed.low + mixed.mid + mixed.high, 0.000_001)
            let bandMasking = (
                overlap(outgoing.low, incoming.low) * mixed.low * 0.42
                    + overlap(outgoing.mid, incoming.mid) * mixed.mid * 0.36
                    + overlap(outgoing.high, incoming.high) * mixed.high * 0.22
            ) / totalBandEnergy
            masking += bandMasking

            let outgoingVocal = clamp(frame.outgoing.vocalPresence)
                * Double(max(frame.outgoingGain, 0)) * amplitude(frame.outgoingMidDB)
            let incomingVocal = clamp(frame.incoming.vocalPresence)
                * Double(max(frame.incomingGain, 0)) * amplitude(frame.incomingMidDB)
            let vocals = min(outgoingVocal, incomingVocal)
            vocalCollision += vocals
            peakVocalCollision = max(peakVocalCollision, vocals)

            let densityOverlap = min(
                clamp(frame.outgoing.rhythmicDensity) * Double(max(frame.outgoingGain, 0)),
                clamp(frame.incoming.rhythmicDensity) * Double(max(frame.incomingGain, 0))
            )
            rhythmicMasking += densityOverlap * bandMasking

            let density = max(
                clamp(frame.outgoing.rhythmicDensity) * Double(max(frame.outgoingGain, 0)),
                clamp(frame.incoming.rhythmicDensity) * Double(max(frame.incomingGain, 0))
            )
            let intensity = mixedEnergy * (0.84 + density * 0.16)
            if frame.progress <= 0.20 {
                earlyIntensity += intensity
                earlyWeight += 1
            }
            if frame.progress >= 0.80 {
                lateIntensity += intensity
                lateWeight += 1
            }
        }

        let count = Double(frames.count)
        let meanShortfall = continuityShortfall / count
        let meanBassShortfall = bassShortfall / count
        let meanMasking = masking / count
        let meanVocalCollision = vocalCollision / count
        let meanRhythmicMasking = rhythmicMasking / count
        let meanHeadroomExcess = headroomExcess / count
        let energyContinuity = exp(-meanShortfall * 5.2 - max(0.72 - minimumEnergyRatio, 0) * 2.2)
        let bassContinuity = exp(-meanBassShortfall * 4.4 - max(0.62 - minimumBassRatio, 0) * 1.8)
        let vocalSafety = clamp(1 - meanVocalCollision * 0.72 - peakVocalCollision * 0.34)
        let maskingSafety = clamp(1 - meanMasking * 0.68)
        let rhythmicClarity = clamp(
            (1 - meanRhythmicMasking * 0.62) * (0.72 + clamp(gridConfidence) * 0.28)
        )
        let headroomSafety = exp(
            -meanHeadroomExcess * 3.0 - max(peakLoadRatio - 1.42, 0) * 1.6
        )
        let early = earlyIntensity / max(earlyWeight, 1)
        let late = lateIntensity / max(lateWeight, 1)
        let directionDelta = (late - early) / max(early, 0.08)
        let directionFit: Double = switch energyIntent {
        case .heat, .doubleHeat: clamp((directionDelta + 0.04) / 0.22)
        case .neutral: exp(-abs(directionDelta) / 0.28)
        case .cool: clamp((-directionDelta + 0.04) / 0.22)
        }
        let score = energyContinuity * 0.24
            + bassContinuity * 0.18
            + vocalSafety * 0.18
            + maskingSafety * 0.11
            + headroomSafety * 0.12
            + rhythmicClarity * 0.10
            + directionFit * 0.07

        var result = MagicMixAuditionResult(
            score: clamp(score),
            energyContinuity: clamp(energyContinuity),
            bassContinuity: clamp(bassContinuity),
            vocalSafety: vocalSafety,
            maskingSafety: maskingSafety,
            headroomSafety: clamp(headroomSafety),
            rhythmicClarity: rhythmicClarity,
            directionFit: clamp(directionFit),
            minimumEnergyRatio: minimumEnergyRatio,
            minimumBassRatio: minimumBassRatio,
            peakLoadRatio: peakLoadRatio,
            peakVocalCollision: peakVocalCollision
        )
        result.preHandoffBassExposure = preHandoffFrames > 0 ? clamp(preHandoffExposure / preHandoffFrames) : 0
        return result
    }

    /// Scores the musical sentence made by two phrase boundaries, rather than
    /// treating each boundary as an isolated marker. A convincing transition
    /// normally lets the old arrangement release while the new arrangement
    /// arrives. Heat weights that arrival most strongly; Cool rewards a real
    /// release without accepting a fresh surge on the destination record.
    nonisolated static func arrangementNarrativeFit(
        outgoingBefore: MagicMixHeatSnapshot,
        outgoingAfter: MagicMixHeatSnapshot,
        incomingBefore: MagicMixHeatSnapshot,
        incomingAfter: MagicMixHeatSnapshot,
        energy: MagicMixEnergy
    ) -> Double {
        func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
        let outgoingChange = heatIntensity(outgoingAfter) - heatIntensity(outgoingBefore)
        let incomingChange = heatIntensity(incomingAfter) - heatIntensity(incomingBefore)
        let outgoingRelease = clamp((0.10 - outgoingChange) / 0.28)
        let incomingArrival = clamp((incomingChange + 0.08) / 0.28)
        let levelContinuity = exp(
            -abs(heatIntensity(incomingAfter) - heatIntensity(outgoingBefore)) / 0.30
        )

        switch energy {
        case .heat, .doubleHeat:
            return outgoingRelease * 0.25 + incomingArrival * 0.65 + levelContinuity * 0.10
        case .neutral:
            return outgoingRelease * 0.45 + incomingArrival * 0.45 + levelContinuity * 0.10
        case .cool:
            let incomingCalm = exp(-max(incomingChange, 0) / 0.10)
                * exp(-max(-incomingChange - 0.18, 0) / 0.12)
            return outgoingRelease * 0.60 + incomingCalm * 0.30 + levelContinuity * 0.10
        }
    }

    /// Extends the boundary score into a six-phrase musical arc. The earlier
    /// score sees the two phrases touching the handoff; this one also asks
    /// whether the departing record completed a coherent sentence and whether
    /// the destination can sustain the promise made at mix-in. In particular,
    /// a bright arrival immediately followed by a breakdown is no longer able
    /// to win on a single attractive boundary frame.
    nonisolated static func arrangementArcFit(
        outgoingApproach: MagicMixHeatSnapshot,
        outgoingBefore: MagicMixHeatSnapshot,
        outgoingAfter: MagicMixHeatSnapshot,
        incomingBefore: MagicMixHeatSnapshot,
        incomingAfter: MagicMixHeatSnapshot,
        incomingSustain: MagicMixHeatSnapshot,
        energy: MagicMixEnergy
    ) -> Double {
        func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
        let approach = heatIntensity(outgoingApproach)
        let source = heatIntensity(outgoingBefore)
        let released = heatIntensity(outgoingAfter)
        let destinationSetup = heatIntensity(incomingBefore)
        let destination = heatIntensity(incomingAfter)
        let sustained = heatIntensity(incomingSustain)
        let boundary = arrangementNarrativeFit(
            outgoingBefore: outgoingBefore,
            outgoingAfter: outgoingAfter,
            incomingBefore: incomingBefore,
            incomingAfter: incomingAfter,
            energy: energy
        )

        // A completed outgoing phrase may be level or build modestly before it
        // releases. A large pre-boundary collapse means the mix point arrived
        // after the musical sentence had already ended.
        let approachContinuity = exp(-max(approach - source, 0) / 0.13)
        let sourceRelease = clamp((source - released + 0.05) / 0.25)
        let outgoingSentence = approachContinuity * 0.35 + sourceRelease * 0.65

        // Sustain is deliberately asymmetric: a continuing build is welcome,
        // while an immediate fall after the handoff is strongly suspicious.
        let postHandoffCliff = max(destination - sustained, 0)
        let sustainSafety = exp(-postHandoffCliff / 0.105)
        let setupArrival = clamp((destination - destinationSetup + 0.07) / 0.26)
        let destinationSentence = sustainSafety * 0.68 + setupArrival * 0.32

        let direction: Double
        switch energy {
        case .heat, .doubleHeat:
            let durableLevel = min(destination, sustained)
            direction = clamp((durableLevel - source + 0.035) / 0.18) * sustainSafety
        case .neutral:
            direction = exp(-abs(sustained - source) / 0.25) * sustainSafety
        case .cool:
            let controlledDrop = clamp((source - sustained + 0.035) / 0.22)
            let excessiveDrop = exp(-max(source - sustained - 0.30, 0) / 0.12)
            let accidentalSurge = exp(-max(sustained - source, 0) / 0.10)
            direction = controlledDrop * excessiveDrop * accidentalSurge * sustainSafety
        }

        return clamp(
            boundary * 0.34
                + outgoingSentence * 0.20
                + destinationSentence * 0.26
                + direction * 0.20
        )
    }

    /// Rates whether two records can support a long, textural techno blend.
    /// Unlike ordinary phrase matching, this rewards a shared propulsive bed:
    /// close tempo, comparable energy/density, compatible low-end weight and
    /// enough vocal space to let percussion and texture coexist for many bars.
    nonisolated static func technoLayerFit(
        tempoDifference: Double,
        energyDifference: Double,
        densityDifference: Double,
        minimumDensity: Double,
        bassDifference: Double,
        maximumVocalPresence: Double
    ) -> Double {
        let tempo = exp(-min(max(tempoDifference, 0), 1) / 0.055)
        let energy = exp(-min(max(energyDifference, 0), 1) / 0.20)
        let groove = exp(-min(max(densityDifference, 0), 1) / 0.16)
        let propulsion = min(max((minimumDensity - 0.18) / 0.34, 0), 1)
        let bass = exp(-min(max(bassDifference, 0), 1) / 0.24)
        let vocalSpace = 1 - min(max(maximumVocalPresence, 0), 1)
        return tempo * 0.20
            + energy * 0.18
            + groove * 0.20
            + propulsion * 0.14
            + bass * 0.10
            + vocalSpace * 0.18
    }

    /// Rates whether two records can be recomposed as a sequence of long,
    /// overlapping texture tiles. The sweet spot is compatible but not
    /// identical: stable energy/groove, enough propulsion, manageable bass,
    /// and moderate timbral contrast so each reveal reads as intentional.
    nonisolated static func mosaicFit(
        energyDifference: Double,
        densityDifference: Double,
        minimumDensity: Double,
        timbreSimilarity: Double,
        bassDifference: Double
    ) -> Double {
        let energy = exp(-min(max(energyDifference, 0), 1) / 0.20)
        let groove = exp(-min(max(densityDifference, 0), 1) / 0.18)
        let propulsion = min(max((minimumDensity - 0.16) / 0.34, 0), 1)
        let timbre = exp(-abs(min(max(timbreSimilarity, 0), 1) - 0.68) / 0.28)
        let bass = exp(-min(max(bassDifference, 0), 1) / 0.28)
        return energy * 0.25
            + groove * 0.20
            + propulsion * 0.16
            + timbre * 0.24
            + bass * 0.15
    }

    /// Perceived phrase intensity used by Heat candidate and handoff planning.
    /// K-weighted loudness and absolute positive flux lead when available;
    /// normalized RGB energy remains a backwards-compatible fallback.
    nonisolated static func heatIntensity(_ snapshot: MagicMixHeatSnapshot) -> Double {
        let energy = min(max(snapshot.energy, 0), 1)
        let density = min(max(snapshot.rhythmicDensity, 0), 1)
        let bass = min(max(snapshot.bassWeight, 0), 1)
        let brightness = min(max(snapshot.brightness, 0), 1)
        guard let loudnessDBFS = snapshot.loudnessDBFS,
              let spectralFluxDBFS = snapshot.spectralFluxDBFS else {
            return energy * 0.55 + density * 0.27 + bass * 0.11 + brightness * 0.07
        }
        // Typical mastered dance records place short-term K-weighted level in
        // roughly this span. Clamping makes bad metadata/cache outliers benign.
        let loudness = min(max((loudnessDBFS + 24) / 18, 0), 1)
        let flux = min(max((spectralFluxDBFS + 55) / 38, 0), 1)
        return loudness * 0.34
            + flux * 0.16
            + energy * 0.24
            + density * 0.17
            + bass * 0.06
            + brightness * 0.03
    }

    /// Near the top of a record's range, demanding the same absolute increase
    /// forever would make Continuous Mix stall. The requirement eases only near
    /// that ceiling; it never permits an actual downward step.
    nonisolated static func minimumAudibleHeatLift(from outgoingIntensity: Double,
                                                  intent: MagicMixEnergy = .heat) -> Double {
        // A preference, not a safety gate: retain the best safe candidate when
        // the pool cannot supply this lift. Ease off near the measured ceiling.
        if intent == .doubleHeat {
            if outgoingIntensity >= 0.90 { return 0 }
            if outgoingIntensity >= 0.78 { return 0.012 }
            if outgoingIntensity >= 0.68 { return 0.04 }
            return 0.075
        }
        if outgoingIntensity >= 0.78 { return 0 }
        if outgoingIntensity >= 0.68 { return 0.018 }
        return 0.035
    }

    /// Cool gets the same directional guarantee as Heat. Near the bottom of a
    /// set's energy range there may be no honest lower step, so the requirement
    /// eases at the floor without ever rewarding an upward move.
    nonisolated static func minimumAudibleCoolDrop(from outgoingIntensity: Double) -> Double {
        if outgoingIntensity <= 0.30 { return 0 }
        if outgoingIntensity <= 0.40 { return 0.018 }
        return 0.035
    }

    /// Energy selection need not accelerate. Follow a naturally faster record
    /// gently, but never manufacture an upward ratchet for slower recordings.
    nonisolated static func heatTempoTarget(startingBPM: Double, destinationBPM: Double) -> Double {
        guard startingBPM > 0 else { return destinationBPM }
        let naturalTarget = startingBPM + max(destinationBPM - startingBPM, 0) * 0.80
        return min(naturalTarget, startingBPM + 2)
    }

    /// A Cool request may follow a naturally slower record down, but must not
    /// raise the live set tempo merely because its selected file is faster.
    nonisolated static func coolTempoTarget(startingBPM: Double, destinationBPM: Double) -> Double {
        guard startingBPM > 0 else { return destinationBPM }
        return startingBPM + min(destinationBPM - startingBPM, 0) * 0.45
    }

    /// Use the actual handoff tempo, not the BPM seen when the next search
    /// happened to begin. Neutral moves partway toward the recording's tempo.
    nonisolated static func soloTempoTargetPercent(
        startingBPM: Double, destinationBPM: Double, energy: MagicMixEnergy
    ) -> Double {
        guard startingBPM.isFinite, destinationBPM.isFinite,
              startingBPM > 0, destinationBPM > 0 else { return 0 }
        let requested: Double = switch energy {
        case .heat, .doubleHeat: heatTempoTarget(startingBPM: startingBPM, destinationBPM: destinationBPM)
        case .cool: coolTempoTarget(startingBPM: startingBPM, destinationBPM: destinationBPM)
        case .neutral: startingBPM + (destinationBPM - startingBPM) * 0.65
        }
        let bounded = min(max(requested, startingBPM - 4), startingBPM + 4)
        return min(max((bounded / destinationBPM - 1) * 100, -50), 50)
    }

    /// The nominal pacing target stays fixed. Musical placement supplies the
    /// variation; do not manufacture an early/late three-track clock pattern
    /// or shorten the next record to repay a better, later previous handoff.
    nonisolated static func continuousPlaybackSeconds(
        sequenceIndex: Int,
        average: TimeInterval = 240
    ) -> TimeInterval {
        MixQualityPolicy.trackSeconds(average)
    }

    /// Musical boundaries get a bounded phrase-sized window, not permission
    /// to search the entire rest of a long record.
    /// If preparation is already late, allow only the shortest complete mix
    /// plus scheduling lead; do not grant a fresh multi-minute play budget.
    nonisolated static func continuousLatestCompletion(
        target: TimeInterval, current: TimeInterval, bpm: Double,
        sourceRate: Double, minimumBars: Int = 16, average: Double = 240
    ) -> TimeInterval {
        let beat = 60 / max(bpm.isFinite ? bpm : 120, 1)
        let rate = max(sourceRate.isFinite ? sourceRate : 1, 0.01)
        let grace = MixCadencePolicy.window(average: average, beatSeconds: beat / rate).late * rate
        let earliestFeasible = max(current, 0) + Double(max(minimumBars, 16) * 4 + 6) * beat
        return max(target + grace, earliestFeasible)
    }

    nonisolated static func continuousEarliestCompletion(target: Double, bpm: Double, sourceRate: Double,
                                                        average: Double = 240) -> Double {
        let rate = max(sourceRate.isFinite ? sourceRate : 1, 0.01)
        let beat = 60 / max(bpm.isFinite ? bpm : 120, 1)
        return target - MixCadencePolicy.window(average: average, beatSeconds: beat / rate).early * rate
    }

    /// A transition is not a valid handoff if the incoming file reaches EOF as
    /// soon as it becomes Master. Continuous mode needs enough exposed audio
    /// to schedule its next decision; a single mix still keeps a useful manual
    /// runway rather than handing the DJ a dead deck.
    nonisolated static func incomingPostMixRunwaySeconds(
        continuous: Bool,
        averagePlaybackSeconds: TimeInterval
    ) -> TimeInterval {
        guard continuous else { return 24 }
        // Legacy 60/90-second settings snap to the 2:00 floor like every other caller.
        let average = MixQualityPolicy.trackSeconds(averagePlaybackSeconds)
        if average < 120 { return MixQualityPolicy.minimumSoloSeconds(average: average) }
        return min(max(average * 0.30, 45), 75)
    }

    /// Constant-power curves keep the established track present while the new
    /// layer arrives. Linear amplitude fades sound like one record is being
    /// removed before the other has taken ownership of the room.
    nonisolated static func equalPowerIn(_ amount: Double) -> Float {
        Float(sin(min(max(amount, 0), 1) * .pi / 2))
    }

    nonisolated static func equalPowerOut(_ amount: Double) -> Float {
        Float(cos(min(max(amount, 0), 1) * .pi / 2))
    }

    /// Establishes the incoming record as a quiet musical layer, brings it to
    /// performance level for the phrase handoff, holds both channel gains while
    /// bass ownership changes, then releases the outgoing record. This ordering
    /// prevents either side from carrying the room before it is ready. Values
    /// are amplitude multipliers.
    nonisolated static func transitionGainFrame(
        progress: Double,
        layerStart: Double,
        bedReached: Double? = nil,
        fullLevelStart: Double,
        handoff: Double,
        sourceReleaseStart: Double,
        exitEnd: Double,
        bedLevel: Float = 0.56
    ) -> MagicMixGainFrame {
        let bed = min(max(bedLevel, 0), 0.72)
        let safeFullStart = min(max(fullLevelStart, layerStart), handoff)
        let safeBedReached = min(max(bedReached ?? safeFullStart, layerStart), safeFullStart)
        let incoming: Float
        if progress < safeBedReached {
            incoming = bed * Float(smooth(segment(progress, layerStart, safeBedReached)))
        } else if progress < safeFullStart {
            incoming = bed
        } else {
            incoming = bed + (1 - bed) * Float(smooth(segment(progress, safeFullStart, handoff)))
        }
        // Give the incoming record priority as it reaches programme level.
        // Leaving both channel faders at unity drives the shared programme
        // limiter several dB into gain reduction; when the outgoing transport
        // stops, that reduction releases and the incoming record appears to
        // jump even though its channel fader never moved. This bounded-power
        // support level preserves an audible overlap without asking the final
        // limiter to behave like a crossfader.
        let overlapPowerLimit: Float = 1.44
        let supportingOutgoing = sqrt(max(overlapPowerLimit - incoming * incoming, 0))
        let safeReleaseStart = max(sourceReleaseStart, handoff)
        let outgoingExit = smooth(segment(
            progress,
            safeReleaseStart,
            max(exitEnd, safeReleaseStart + 0.000_001)
        ))
        return MagicMixGainFrame(
            outgoing: min(supportingOutgoing, 1) * equalPowerOut(outgoingExit),
            incoming: incoming
        )
    }

    /// Blends, Loop Out and Echo Out use the remaining tail, with only a beat of
    /// silence before transport stops. Other effect/cut styles exit earlier.
    nonisolated static func transitionExitWindow(
        handoff: Double,
        holdBars: Double,
        exitBars: Double,
        totalBars: Int,
        retainsSourceTail: Bool = false
    ) -> MagicMixExitWindow {
        let bars = max(totalBars, 1)
        let bar = 1 / Double(bars)
        let soloBars = retainsSourceTail ? 0.25 : (bars >= 32 ? 2.0 : 1.0)
        let soloStart = min(max(handoff + bar, 1 - soloBars * bar), 1)
        let available = max(soloStart - handoff, bar)
        let releaseDuration = min(max(exitBars, 1) * bar, available)
        let desiredStart = handoff + max(holdBars, 0) * bar
        let latestStart = max(handoff, soloStart - releaseDuration)
        let releaseStart = min(max(desiredStart, handoff), latestStart)
        let releaseEnd = retainsSourceTail ? soloStart : min(releaseStart + releaseDuration, soloStart)
        return MagicMixExitWindow(
            releaseStart: releaseStart,
            releaseEnd: releaseEnd,
            soloStart: soloStart
        )
    }

    /// Constant-power exchange for one EQ band. Values are dB controls, but
    /// interpolation happens in amplitude so the summed band does not develop
    /// the deep hole caused by two simultaneous linear dB cuts.
    nonisolated static func bandExchange(
        progress: Double,
        start: Double,
        end: Double,
        outgoingStart: Float,
        incomingTarget: Float = 0,
        floorDB: Float = -24
    ) -> MagicMixBassFrame {
        let amount = smooth(segment(progress, start, max(end, start + 0.000_001)))
        let outgoingAmplitude = pow(10, outgoingStart / 20) * equalPowerOut(amount)
        let incomingAmplitude = pow(10, incomingTarget / 20) * equalPowerIn(amount)
        return MagicMixBassFrame(
            outgoingLow: max(floorDB, amplitudeToDB(outgoingAmplitude)),
            incomingLow: max(floorDB, amplitudeToDB(incomingAmplitude))
        )
    }

    /// The planned low-end sum as a linear factor, 0.15…1. A position below
    /// the desk's cut stop is not a knob position a plan may intend (the
    /// choreography never writes one, the validator rejects one), so it reads
    /// as a demand for the full low end and a kill is judged as a fault.
    nonisolated static func plannedLowExpectation(outgoingLowDB: Float, incomingLowDB: Float) -> Double {
        guard plannedLowIsAKnobPosition(outgoingLowDB), plannedLowIsAKnobPosition(incomingLowDB) else { return 1 }
        let outgoing = Double(pow(10, outgoingLowDB / 20)), incoming = Double(pow(10, incomingLowDB / 20))
        return min(max(hypot(outgoing, incoming), plannedEmptyLowExpectation * 0.5), 1)
    }

    /// Below this planned low expectation (about −10 dB) the plan means the
    /// room to be empty of bass, as in a breath, and the auditions do not
    /// score the low band there. Above it a planned dip is a scaling factor.
    nonisolated static let plannedEmptyLowExpectation = 0.3

    /// The longest a plan may deliberately run below the low-band expectation.
    /// A staged handoff includes the lower half of the outgoing knob turn, the
    /// one-beat separation, and the lower half of the incoming turn. That can
    /// span almost three bars for the eight-beat rhythmic turn even though
    /// both LOW controls are fully down together for only one or two beats.
    /// Longer gaps are treated as programme loss.
    nonisolated static let plannedEmptyLowAllowanceBars = 3.0

    /// Half a decibel below the cut stop, for interpolation rounding.
    nonisolated static func plannedLowIsAKnobPosition(_ dB: Float) -> Bool {
        dB.isFinite && dB >= ChannelEQLaw.minimumDB - 0.5
    }

    /// Auto must not turn one effective technique into the application's
    /// signature tic. A manually requested Bass Swap remains authoritative,
    /// while automatic selection gives the room at least three other mixes
    /// before considering another one.
    nonisolated static func bassSwapIsCoolingDown(recentStyles: [MagicMixStyle]) -> Bool {
        recentStyles.suffix(3).contains(.bassSwap)
    }

    /// A zero-slope, zero-acceleration curve for exposed mixer automation.
    /// The quintic endpoints are less mechanical than cubic smoothstep when
    /// several EQ stages meet at a phrase boundary.
    nonisolated static func finesseProgress(
        _ progress: Double,
        start: Double,
        end: Double
    ) -> Double {
        let value = segment(progress, start, max(end, start + 0.000_001))
        return value * value * value * (value * (value * 6 - 15) + 10)
    }

    /// Reserves the final two bars for every incoming processor to arrive at
    /// its post-transition state. Style and vocal choreography can otherwise
    /// leave a small EQ/filter difference for the cleanup write, turning a
    /// logically correct handoff into an audible pop at exactly 100%.
    nonisolated static func terminalSettlementProgress(
        progress: Double,
        handoff: Double,
        barFraction: Double
    ) -> Double {
        let bar = min(max(barFraction, 0.000_001), 0.25)
        let start = max(handoff + bar, 1 - bar * 2)
        return finesseProgress(progress, start: min(start, 1 - bar * 0.5), end: 1)
    }

    /// Interpolate an EQ control in linear amplitude rather than directly in
    /// dB. This prevents the last few dB near neutral from arriving with a much
    /// larger audible step than the early movement near a full cut.
    nonisolated static func amplitudeBlendDB(
        _ startDB: Float,
        _ endDB: Float,
        amount: Double
    ) -> Float {
        amplitudeInterpolatedDB(startDB, endDB, amount: amount)
    }

    /// Joins two amplitude-domain EQ moves with flat derivatives at the knee.
    /// It is used for Techno Layer's texture/body/lead choreography so a stage
    /// boundary cannot sound like an abrupt change of automation policy.
    nonisolated static func finessedBandValue(
        progress: Double,
        start: Double,
        knee: Double,
        end: Double,
        startDB: Float,
        kneeDB: Float,
        endDB: Float
    ) -> Float {
        let safeKnee = min(max(knee, start), end)
        if progress <= safeKnee {
            return amplitudeBlendDB(
                startDB,
                kneeDB,
                amount: finesseProgress(progress, start: start, end: safeKnee)
            )
        }
        return amplitudeBlendDB(
            kneeDB,
            endDB,
            amount: finesseProgress(progress, start: safeKnee, end: end)
        )
    }

    /// Club-style bass swap for a real incoming drop. The outgoing bass stays
    /// nearly intact until late in the preceding bar and remains as a short,
    /// attenuated tail after beat one. Meanwhile the established incoming bed
    /// is deliberately pulled back before the boundary, then returns with a
    /// brief content-limited boost. This creates anticipation and impact rather
    /// than sounding like two EQ knobs crossing at the same instant.
    nonisolated static func dropImpactFrame(
        progress: Double,
        handoff: Double,
        barFraction: Double,
        outgoingStart: Float,
        incomingBoostDB: Float,
        pullbackFloor: Float,
        outgoingTailAttenuationDB: Float
    ) -> MagicMixDropImpactFrame {
        let bar = max(barFraction, 0.000_001)
        // Knob range of the DJM-V10 channel LOW in EQ mode (build 330).
        let floorDB: Float = ChannelEQLaw.minimumDB
        let boostDB = min(max(incomingBoostDB, 0), ChannelEQLaw.maximumDB)
        let pullFloor = min(max(pullbackFloor, 0.48), 0.82)
        let tailDB = max(floorDB, outgoingStart - min(max(outgoingTailAttenuationDB, 6), 14))

        let exchangeStart = handoff - 0.75 * bar
        let exchange = smooth(segment(progress, exchangeStart, handoff))
        let retainedOutgoing = pow(exchange, 1.75)
        let delayedIncoming = pow(exchange, 2.0)

        let outgoingLow: Float
        let incomingLow: Float
        if progress <= handoff {
            outgoingLow = amplitudeInterpolatedDB(
                outgoingStart,
                tailDB,
                amount: retainedOutgoing
            )
            incomingLow = amplitudeInterpolatedDB(
                floorDB,
                boostDB,
                amount: delayedIncoming
            )
        } else {
            outgoingLow = amplitudeInterpolatedDB(
                tailDB,
                floorDB,
                amount: smooth(segment(progress, handoff, handoff + 0.75 * bar))
            )
            let boostRelease = smooth(segment(
                progress,
                handoff + 0.25 * bar,
                handoff + 1.5 * bar
            ))
            incomingLow = interpolate(boostDB, 0, boostRelease)
        }

        let dipIn = smooth(segment(progress, handoff - 1.5 * bar, handoff - 0.75 * bar))
        let rebound = smooth(segment(progress, handoff - 0.125 * bar, handoff))
        let punchRelease = smooth(segment(progress, handoff + 0.25 * bar, handoff + 1.25 * bar))
        let preDropScale = interpolate(1, pullFloor, dipIn)
        let hitScale = interpolate(preDropScale, 1.08, rebound)
        let incomingGainScale = progress <= handoff
            ? hitScale
            : interpolate(1.08, 1, punchRelease)

        // Strip upper energy from the outgoing record during the anticipation
        // pocket without removing its bass pressure. The incoming brightness
        // and presence overshoot only after the downbeat, then settle with the
        // bass boost rather than remaining as a hidden gain change.
        let anticipation = smooth(segment(progress, handoff - bar, handoff - 0.5 * bar))
        let impactRise = smooth(segment(progress, handoff - 0.125 * bar, handoff))
        let impactRelease = 1 - smooth(segment(
            progress,
            handoff + 0.25 * bar,
            handoff + 1.25 * bar
        ))
        let impact = impactRise * impactRelease

        return MagicMixDropImpactFrame(
            outgoingLow: outgoingLow,
            incomingLow: incomingLow,
            incomingGainScale: incomingGainScale,
            outgoingMidTrimDB: Float(-6 * anticipation),
            outgoingHighTrimDB: Float(-4.5 * anticipation),
            incomingMidBoostDB: min(boostDB * 0.42, 1.6) * Float(impact),
            incomingHighBoostDB: min(boostDB * 0.28, 1.0) * Float(impact)
        )
    }

    private nonisolated static func amplitudeToDB(_ amplitude: Float) -> Float {
        20 * log10(max(amplitude, 0.000_001))
    }

    private nonisolated static func amplitudeInterpolatedDB(
        _ startDB: Float,
        _ endDB: Float,
        amount: Double
    ) -> Float {
        let clamped = Float(min(max(amount, 0), 1))
        let startAmplitude = pow(10, startDB / 20)
        let endAmplitude = pow(10, endDB / 20)
        return amplitudeToDB(startAmplitude + (endAmplitude - startAmplitude) * clamped)
    }

    private nonisolated static func segment(_ value: Double, _ start: Double, _ end: Double) -> Double {
        min(max((value - start) / max(end - start, 0.000_001), 0), 1)
    }

    private nonisolated static func smooth(_ value: Double) -> Double {
        value * value * (3 - 2 * value)
    }

    private nonisolated static func interpolate(_ start: Float, _ end: Float, _ amount: Double) -> Float {
        start + (end - start) * Float(min(max(amount, 0), 1))
    }
}
