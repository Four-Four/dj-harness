// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Descriptor audition, structural/vocal evidence and deterministic tie-breaking used by all placement searches.
extension MixPlanner {
    /// Applies the proposed performance envelope to short cached audio slices
    /// across the complete overlap. This is the planner's final audition: cue
    /// point, length and style now have to work together before any deck is
    /// started or any live mixer control is touched.
    func auditionedPlacement(
        _ placement: MusicalPlacement,
        outgoing: MixPlanningDeck,
        incoming: MixPlanningDeck
    ) -> MusicalPlacement? {
        guard MixHandoffRules.phraseAlignmentRejection(
            outgoingGrid: outgoing.beatGridMap, outgoingTime: placement.start,
            incomingGrid: incoming.beatGridMap, incomingTime: placement.entry) == nil else { return nil }
        guard let outgoingAudio = outgoing.audioIntelligence,
              let incomingAudio = incoming.audioIntelligence,
              let outgoingBPM = outgoing.bpm, outgoingBPM > 0,
              let incomingBPM = incoming.bpm, incomingBPM > 0 else { return nil }
        let beat = 60 / outgoingBPM
        let duration = Double(placement.bars * 4) * beat
        let incomingRate = outgoingBPM / incomingBPM
        let performance = transitionPerformanceProfile(
            outgoing: outgoing,
            incoming: incoming,
            outgoingStart: placement.start,
            incomingEntry: placement.entry,
            duration: duration,
            incomingRate: incomingRate,
            handoff: placement.handoff,
            bars: placement.bars,
            style: placement.style,
            incomingBoundaryKind: placement.incomingKind
        )
        let source = outgoingControls ?? outgoing.controls
        let rawScore = TransitionPlan(
            bars: placement.bars, style: placement.style,
            startTime: placement.start, incomingEntryTime: placement.entry,
            bassHandoff: placement.handoff, vocalMode: vocalMixMode(for: placement.vocals),
            tempoTargetPercent: 0, heatLift: placement.heatLift, performance: performance,
            outgoingBoundaryKind: placement.outgoingKind, incomingBoundaryKind: placement.incomingKind
        )
        let score = arranged(EchoCutEnvelope.compact(rawScore, outgoingBPM: outgoingBPM, incomingBPM: incomingBPM),
                             outgoing: outgoing, incoming: incoming)
        guard MixMusicalSafety.rejection(plan: score, outgoing: outgoing, incoming: incoming,
            source: source, intensity: mixIntensity) == nil else { return nil }
        let performedDuration = Double(score.bars * 4) * beat
        let sampleCount = score.style == .echoCut
            ? min(max(score.bars * 8, 64), 128) : min(max(placement.bars * 2, 48), 128)
        let loop = AuditionLoopSequence(bars: score.bars, handoff: score.bassHandoff, beatSeconds: beat)
        let frames = (0..<sampleCount).map { index -> MagicMixAuditionFrame in
            let progress = (Double(index) + 0.5) / Double(sampleCount)
            let elapsed = performedDuration * progress
            var frame = TransitionEnvelope.descriptorFrame(
                progress: progress, plan: score, source: source, intensity: mixIntensity,
                outgoing: auditionSlice(outgoingAudio, at: score.startTime
                    + (score.style == .loopOut ? loop.sourceTime(at: elapsed) : elapsed)),
                incoming: auditionSlice(incomingAudio, at: score.incomingEntryTime + performedDuration * progress * incomingRate)
            )
            frame.incomingTrackBassWeight = incomingAudio.bassWeight
            return frame
        }

        let gridFit = transitionGridFit(
            outgoing: outgoing,
            outgoingStart: score.startTime,
            incoming: incoming,
            incomingStart: score.incomingEntryTime,
            bars: score.bars
        )
        let gridConfidence = (gridFit?.confidence ?? 0.35)
            * exp(-abs(gridFit?.driftSeconds ?? 0.08) / 0.08)
        let result = MagicMixAutomationMath.auditionTransition(
            frames: frames,
            handoff: score.bassHandoff,
            energyIntent: mixEnergy,
            gridConfidence: gridConfidence,
            barFraction: 1 / Double(max(score.bars, 1))
        )
        guard result.isViable else { return nil }
        let repetitionPenalty = requestedTransitionStyle == nil
            ? MixQualityPolicy.repetitionPenalty(style: placement.style, recent: recentStyles) : 0
        let commonPenalty = MixOverlapCompatibility.harmonicPenalty(outgoing: outgoing.musicalKey,
                incoming: incoming.musicalKey, frames: frames, duration: performedDuration)
            + MixQualityPolicy.directionReversalPenalty(delta: placement.heatLift, intent: mixEnergy)
            + soloOpportunityPenalty(start: placement.start, outgoing: outgoing)
            + MixHandoffRules.preHandoffBassExposurePenalty(result.preHandoffBassExposure)
        let rankedScore = MixPlacementScorer.descriptorAdjustedScore(
            placement: placement.score, audition: result.score, repetitionPenalty: repetitionPenalty) - commonPenalty
        let admissionScore = MixPlacementScorer.descriptorAdjustedScore(
            placement: placement.score - placement.musicalAdjustment,
            audition: result.score, repetitionPenalty: repetitionPenalty) - commonPenalty
        return MusicalPlacement(
            bars: placement.bars,
            start: placement.start,
            entry: placement.entry,
            handoff: placement.handoff,
            outgoingKind: placement.outgoingKind,
            incomingKind: placement.incomingKind,
            style: placement.style,
            vocals: placement.vocals,
            heatLift: placement.heatLift,
            score: rankedScore,
            musicalAdjustment: placement.musicalAdjustment,
            admissionScore: admissionScore,
            candidateType: placement.candidateType
        )
    }

    private func soloOpportunityPenalty(start: Double, outgoing: MixPlanningDeck) -> Double {
        guard bestChoice, !activeEmergencyMode, let protection = soloProtection,
              outgoing.url.map(Self.trackIdentity) == protection.identity else { return 0 }
        return BestMixOpportunity.shortSoloPenalty(seconds: (start - protection.start) / max(outgoing.waveformPlaybackRate, 0.01),
            bpm: outgoing.effectiveBPM ?? outgoing.bpm ?? 120)
    }

    func auditionSlice(
        _ intelligence: TrackAudioIntelligence,
        at time: TimeInterval
    ) -> MagicMixAuditionSlice {
        if let frame = transitionFrame(intelligence, at: time) {
            return MagicMixAuditionSlice(
                energy: frame.energy,
                bassWeight: frame.bassWeight,
                brightness: frame.brightness,
                rhythmicDensity: frame.rhythmicDensity,
                vocalPresence: intelligence.vocalEvidence(at: time),
                loudnessDBFS: frame.loudnessDBFS
            )
        }
        let phrase = phraseProfile(intelligence, at: time)
        return MagicMixAuditionSlice(
            energy: phrase?.energy ?? intelligence.energy,
            bassWeight: phrase?.bassWeight ?? intelligence.bassWeight,
            brightness: phrase?.brightness ?? intelligence.brightness,
            rhythmicDensity: phrase?.rhythmicDensity ?? intelligence.rhythmicDensity,
            vocalPresence: intelligence.vocalEvidence(at: time),
            loudnessDBFS: phrase?.loudnessDBFS ?? intelligence.loudnessDBFS
        )
    }

    func cueHints(for deck: MixPlanningDeck) -> [MixCueHint] {
        guard let bpm = deck.bpm else { return [] }
        return MixCueHints.make(
            hotCues: deck.hotCues,
            memoryCues: deck.memoryCues,
            duration: deck.duration, bpm: bpm, downbeatOffset: deck.downbeatOffset,
            grid: deck.beatGridMap
        )
    }

    func structuralBoundaries(for deck: MixPlanningDeck, knowledge supplied: MusicalPlacementKnowledge.Timeline? = nil) -> [StructuralBoundary] {
        guard let intelligence = deck.audioIntelligence,
              let bpm = deck.bpm, bpm > 0 else { return [] }
        var boundaries = MixCuePlanner.boundaries(in: intelligence, hints: cueHints(for: deck), beat: 60 / bpm)
        let beat = 60 / bpm
        for gap in VocalMixArrangement.quietGaps(audio: intelligence, duration: deck.duration, beat: beat) {
            let time = alignedBarTime(gap.start, deck: deck, rule: .up)
            guard time + beat * 16 <= gap.end,
                  !boundaries.contains(where: { abs($0.time - time) < beat / 2 }),
                  let before = intelligence.phrase(at: max(time - beat / 2, 0)),
                  let after = intelligence.phrase(at: time) else { continue }
            boundaries.append(StructuralBoundary(time: time,
                approach: intelligence.phrase(at: max(time - beat * 32, 0)) ?? before,
                before: before, after: after,
                sustain: intelligence.phrase(at: min(time + beat * 32, deck.duration - 0.01)) ?? after,
                salience: 0.25))
        }
        // Line endings can be useful even when the next instrumental gap is
        // shorter than four bars. They are candidate handoffs, never automatic
        // safe exits: the complete performed overlap must still pass audition.
        let voiceEnds = (intelligence.vocalRegions ?? []).map { $0.end + beat * 0.5 }
            .filter { $0 >= deck.currentTime && $0 < deck.duration - beat * 4 }
        for rawTime in voiceEnds.prefix(12) {
            let time = alignedBarTime(rawTime, deck: deck, rule: .up)
            guard !boundaries.contains(where: { abs($0.time - time) < beat / 2 }),
                  intelligence.vocalEvidence(at: time) < 0.48,
                  let before = intelligence.phrase(at: max(time - beat / 2, 0)),
                  let after = intelligence.phrase(at: time) else { continue }
            boundaries.append(StructuralBoundary(time: time,
                approach: intelligence.phrase(at: max(time - beat * 32, 0)) ?? before,
                before: before, after: after,
                sustain: intelligence.phrase(at: min(time + beat * 32, deck.duration - 0.01)) ?? after,
                salience: 0.25))
        }
        if mixEnergy == .cool, let timeline = CoolMixPolicy.Timeline(audio: intelligence, bpm: bpm) {
            for rawTime in timeline.pocketTimes() {
                let time = alignedBarTime(rawTime, deck: deck, rule: .toNearestOrAwayFromZero)
                guard !boundaries.contains(where: { abs($0.time - time) < 30 / bpm }),
                      let before = intelligence.phrase(at: max(time - 30 / bpm, 0)),
                      let after = intelligence.phrase(at: time) else { continue }
                boundaries.append(StructuralBoundary(time: time,
                    approach: intelligence.phrase(at: max(time - timeline.bar * 8, 0)) ?? before,
                    before: before, after: after,
                    sustain: intelligence.phrase(at: min(time + timeline.bar * 8, timeline.duration - 0.01)) ?? after,
                    salience: 0.25))
            }
        }
        if let knowledge = supplied ?? MusicalPlacementKnowledge.Timeline(deck) {
            for event in knowledge.eventTimes() {
                let time = alignedBarTime(event, deck: deck, rule: .up)
                guard time > 0, time < deck.duration,
                      let before = intelligence.phrase(at: max(time - beat / 2, 0)),
                      let after = intelligence.phrase(at: time) else { continue }
                let opportunity = knowledge.exitOpportunity(at: time)
                if let index = boundaries.firstIndex(where: { abs($0.time - time) < beat / 2 }) {
                    boundaries[index].exitOpportunity = max(boundaries[index].exitOpportunity, opportunity)
                } else {
                    boundaries.append(StructuralBoundary(time: time,
                        approach: intelligence.phrase(at: max(time - beat * 32, 0)) ?? before,
                        before: before, after: after,
                        sustain: intelligence.phrase(at: min(time + beat * 32, deck.duration - 0.01)) ?? after,
                        salience: min(max(knowledge.arrival(at: time), opportunity * 0.5), 1),
                        exitOpportunity: opportunity))
                }
            }
        }
        return boundaries.sorted { $0.time < $1.time }
    }

    /// With the decks supplied, the stem-measured structure refines the label
    /// kinds at the two boundaries: an outgoing handoff inside its
    /// stem-measured outro is weighted as `.outro`; an incoming boundary
    /// inside its stem-measured intro or a stem-detected breakdown is weighted
    /// as `.intro` or `.breakdown`. Silence in the drum and bass stems is
    /// measured; a "drop" label over it is not.
    func structuralPairFit(
        outgoing: StructuralBoundary,
        incoming: StructuralBoundary,
        outgoingDeck: MixPlanningDeck? = nil,
        incomingDeck: MixPlanningDeck? = nil
    ) -> Double {
        let outgoingKind: PhraseKind = outgoingDeck.flatMap { stemKind(at: outgoing.time, deck: $0) } == .outro
            ? .outro : outgoing.after.kind
        let incomingKind: PhraseKind = switch incomingDeck.flatMap({ stemKind(at: incoming.time, deck: $0) }) {
        case .intro: .intro
        case .breakdown: .breakdown
        default: incoming.after.kind
        }
        var outgoingRole: Double = switch outgoingKind {
        case .outro: 1.0
        case .breakdown: 0.92
        case .verse: 0.66
        case .build: 0.54
        case .chorus: 0.44
        case .drop: mixEnergy.isHeating ? 0.58 : 0.35
        case .intro: 0.22
        }
        if outgoing.exitOpportunity > 0 {
            outgoingRole = max(outgoingRole, 0.65 + outgoing.exitOpportunity * 0.30)
        }
        let incomingRole: Double = switch mixEnergy {
        case .heat, .doubleHeat:
            switch incomingKind {
            case .drop: 1.0
            case .chorus: 0.94
            case .build: 0.78
            case .verse: 0.68
            case .intro: 0.48
            case .breakdown: 0.25
            case .outro: 0.08
            }
        case .neutral:
            switch incomingKind {
            case .chorus: 0.91
            case .drop: 0.88
            case .verse: 0.84
            case .build: 0.72
            case .intro: 0.58
            case .breakdown: 0.50
            case .outro: 0.08
            }
        case .cool:
            switch incomingKind {
            case .breakdown: 0.94
            case .verse: 0.86
            case .intro: 0.76
            case .chorus: 0.62
            case .build: 0.56
            case .drop: 0.40
            case .outro: 0.08
            }
        }
        var narrative = (outgoingRole + incomingRole) * 0.5
        if (outgoing.before.kind == .drop || outgoing.before.kind == .chorus),
           (outgoingKind == .breakdown || outgoingKind == .outro) {
            narrative += 0.12
        }
        if incoming.before.kind == .build,
           (incomingKind == .drop || incomingKind == .chorus) {
            narrative += mixEnergy == .cool ? 0.02 : 0.14
        }
        if mixEnergy != .cool, outgoingKind == .breakdown, incomingKind == .breakdown {
            narrative -= 0.28
        }
        if outgoingKind == .outro, incomingKind == .outro {
            narrative -= 0.38
        }
        return min(max(narrative, 0), 1)
    }

    func suggestedEntryDistancePenalty(
        entry: TimeInterval,
        suggestion: TimeInterval?,
        barDuration: TimeInterval
    ) -> Double {
        guard let suggestion else { return 0 }
        return min(abs(entry - suggestion) / max(barDuration * 16, 1), 1)
    }

    func vocalConflictPenalty(
        outgoing: TrackAudioIntelligence,
        outgoingStart: TimeInterval,
        incoming: TrackAudioIntelligence,
        incomingStart: TimeInterval,
        duration: TimeInterval,
        incomingRate: Double,
        handoff: Double,
        bars: Int
    ) -> Double {
        if let source = outgoing.vocalRegions, let destination = incoming.vocalRegions {
            let a = VocalMixArrangement.relative(source, start: outgoingStart, rate: 1, duration: duration)
            let b = VocalMixArrangement.relative(destination, start: incomingStart, rate: incomingRate, duration: duration)
            return VocalMixArrangement.conflict(outgoing: a, incoming: b, handoff: duration * handoff,
                beat: duration / Double(max(bars * 4, 1))).penalty(duration: duration)
        }
        let sampleCount = max(32, bars * 2)
        var weightedCollision = 0.0
        var weightTotal = 0.0
        var peakCollision = 0.0
        var wrongLead = 0.0
        for index in 0..<sampleCount {
            let fraction = (Double(index) + 0.5) / Double(sampleCount)
            let outgoingVocal = vocalScore(outgoing, at: outgoingStart + duration * fraction)
            let incomingVocal = vocalScore(incoming, at: incomingStart + duration * fraction * incomingRate)
            let collision = min(outgoingVocal, incomingVocal)
            let boundaryDistance = abs(fraction - handoff)
            let boundaryWeight = 0.65 + exp(-boundaryDistance / 0.08) * 0.75
            weightedCollision += collision * boundaryWeight
            weightTotal += boundaryWeight
            peakCollision = max(peakCollision, collision)
            if fraction < handoff {
                wrongLead += incomingVocal * outgoingVocal * 0.45
            } else {
                wrongLead += outgoingVocal * (0.25 + incomingVocal * 0.75)
            }
        }
        let meanCollision = weightedCollision / max(weightTotal, 0.000_001)
        let leadPenalty = wrongLead / Double(sampleCount)
        return min(max(meanCollision * 0.54 + peakCollision * 0.30 + leadPenalty * 0.16, 0), 1)
    }

    func transitionFrame(
        _ intelligence: TrackAudioIntelligence?,
        at time: TimeInterval
    ) -> TransitionAudioFrame? {
        intelligence?.transitionFrame(at: time)
            ?? intelligence?.transitionFrames?.last(where: { time >= $0.start })
    }

    func heatSnapshot(
        _ intelligence: TrackAudioIntelligence,
        at time: TimeInterval
    ) -> MagicMixHeatSnapshot {
        if let frame = transitionFrame(intelligence, at: time) {
            return MagicMixHeatSnapshot(
                energy: frame.energy,
                rhythmicDensity: frame.rhythmicDensity,
                bassWeight: frame.bassWeight,
                brightness: frame.brightness,
                loudnessDBFS: frame.loudnessDBFS,
                spectralFluxDBFS: frame.spectralFluxDBFS
            )
        }
        return heatSnapshot(phraseProfile(intelligence, at: time), fallback: intelligence)
    }

    func phraseProfile(
        _ intelligence: TrackAudioIntelligence?,
        at time: TimeInterval
    ) -> PhraseAudioIntelligence? {
        intelligence?.phrase(at: time)
    }

    func heatSnapshot(
        _ phrase: PhraseAudioIntelligence?,
        fallback: TrackAudioIntelligence?
    ) -> MagicMixHeatSnapshot {
        MagicMixHeatSnapshot(
            energy: phrase?.energy ?? fallback?.energy ?? 0.5,
            rhythmicDensity: phrase?.rhythmicDensity ?? fallback?.rhythmicDensity ?? 0.5,
            bassWeight: phrase?.bassWeight ?? fallback?.bassWeight ?? 0.33,
            brightness: phrase?.brightness ?? fallback?.brightness ?? 0.33,
            loudnessDBFS: phrase?.loudnessDBFS ?? fallback?.loudnessDBFS,
            spectralFluxDBFS: phrase?.spectralFluxDBFS ?? fallback?.spectralFluxDBFS
        )
    }

    func vocalScore(_ intelligence: TrackAudioIntelligence?, at time: TimeInterval) -> Double {
        intelligence?.vocalEvidence(at: time) ?? 0.5
    }

    func vocalProfile(
        outgoing: TrackAudioIntelligence?,
        outgoingStart: TimeInterval,
        incoming: TrackAudioIntelligence?,
        incomingStart: TimeInterval,
        duration: TimeInterval,
        incomingRate: Double
    ) -> (outgoing: Double, incoming: Double, overlap: Double) {
        if let source = outgoing?.vocalRegions, let destination = incoming?.vocalRegions {
            let a = VocalMixArrangement.relative(source, start: outgoingStart, rate: 1, duration: duration)
            let b = VocalMixArrangement.relative(destination, start: incomingStart, rate: incomingRate, duration: duration)
            let collision = VocalMixArrangement.conflict(outgoing: a, incoming: b, handoff: duration * 0.65, beat: 0.5)
            // A short, clear vocal line must not disappear in a long mix's
            // average. These values select voice ownership, not loudness.
            return (a.reduce(0) { $0 + $1.end - $1.start } / max(duration, 1) * 0.85,
                    b.reduce(0) { $0 + $1.end - $1.start } / max(duration, 1) * 0.85,
                    collision.seconds > 0.5 ? max(0.1, collision.seconds / max(duration, 1)) : 0)
        }
        let sampleCount = 64
        var outgoingTotal = 0.0
        var incomingTotal = 0.0
        var overlapTotal = 0.0
        for index in 0..<sampleCount {
            let fraction = (Double(index) + 0.5) / Double(sampleCount)
            let outgoingVocal = vocalScore(outgoing, at: outgoingStart + duration * fraction)
            let incomingVocal = vocalScore(incoming, at: incomingStart + duration * fraction * incomingRate)
            outgoingTotal += outgoingVocal
            incomingTotal += incomingVocal
            overlapTotal += min(max((outgoingVocal + incomingVocal - 0.78) / 1.22, 0), 1)
        }
        return (
            outgoingTotal / Double(sampleCount),
            incomingTotal / Double(sampleCount),
            overlapTotal / Double(sampleCount)
        )
    }

    func vocalMixMode(
        for profile: (outgoing: Double, incoming: Double, overlap: Double)
    ) -> VocalMixMode {
        if profile.overlap > 0.075 {
            return .avoidOverlap
        }
        if profile.outgoing > 0.48 { return .protectOutgoing }
        if profile.incoming > 0.48 { return .revealIncoming }
        return .instrumental
    }

    nonisolated static func trackIdentity(_ url: URL) -> String {
        url.standardizedFileURL.path.precomposedStringWithCanonicalMapping.lowercased()
    }

    nonisolated static func normalizedGenre(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    func deterministicFraction(_ value: String) -> Double {
        var hash: UInt64 = 14_695_981_039_346_656_037
        hash ^= sessionSeed
        hash &*= 1_099_511_628_211
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return Double(hash % 10_000) / 10_000
    }
}
