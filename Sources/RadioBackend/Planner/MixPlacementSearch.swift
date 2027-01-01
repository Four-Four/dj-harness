// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Paired-boundary and continuous-groove candidate generation. Ranking weights and acceptance gates live in the shared policies.
extension MixPlanner {
    /// Reads both arrangements end-to-end, then pairs a structural change in
    /// the outgoing record with a structural change in the incoming record.
    /// Candidates use phrase changes or measured musical windows, snapped to
    /// the bar grid; mix length is selected only
    /// after vocal safety, energy trajectory and narrative fit are known.
    func pairedMusicalPlacement(
        outgoing: MixPlanningDeck,
        incoming: MixPlanningDeck,
        candidateID: String,
        suggestedEntryTime: TimeInterval?,
        desiredCompletionTime: TimeInterval?,
        exitEvaluation: IncomingExitEvaluation?,
        collect: (([MusicalPlacement]) -> Void)? = nil
    ) -> MusicalPlacement? {
        guard let outgoingAudio = outgoing.audioIntelligence,
              let incomingAudio = incoming.audioIntelligence,
              outgoingAudio.isCurrent,
              incomingAudio.isCurrent,
              let outgoingBPM = outgoing.bpm, outgoingBPM > 0,
              let incomingBPM = incoming.bpm, incomingBPM > 0 else { return nil }
        let outgoingKnowledge = screeningOutgoingKnowledge ?? MusicalPlacementKnowledge.Timeline(outgoing)
        let incomingKnowledge = MusicalPlacementKnowledge.Timeline(incoming)
        let outgoingBoundaries = screeningOutgoingBoundaries ?? structuralBoundaries(for: outgoing, knowledge: outgoingKnowledge)
        let incomingBoundaries = structuralBoundaries(for: incoming, knowledge: incomingKnowledge)
        guard !outgoingBoundaries.isEmpty, !incomingBoundaries.isEmpty else { return nil }

        let beat = 60 / outgoingBPM
        let barDuration = beat * 4
        let incomingRate = outgoingBPM / incomingBPM
        let earliest = alignedBarTime(earliestMusicalStart(outgoing, beat: beat), deck: outgoing, rule: .up)
        let latestCompletion = cadenceDeadline(outgoing: outgoing, desiredCompletion: desiredCompletionTime)
        let maximumWaitStart = alignedBarTime(
            outgoing.currentTime + barDuration * 32,
            deck: outgoing,
            rule: .down
        )
        // Cache bounded local evidence once per boundary, outside the paired
        // style/length search. Cool's return-to-groove measurement is distinct
        // from the quiet area in which the actual exchange takes place.
        let coolOutgoing = mixEnergy == .cool ? CoolMixPolicy.Timeline(audio: outgoingAudio, bpm: outgoingBPM) : nil
        let coolIncoming = mixEnergy == .cool ? CoolMixPolicy.Timeline(audio: incomingAudio, bpm: incomingBPM) : nil
        let strategy = strategyProfile(outgoing: outgoing, incoming: incoming)
        let outgoingMoments = Dictionary(outgoingBoundaries.compactMap { boundary in
            coolOutgoing?.moment(at: boundary.time).map { (boundary.time, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let incomingMoments = Dictionary(incomingBoundaries.compactMap { boundary in
            coolIncoming?.moment(at: boundary.time).map { (boundary.time, $0) }
        }, uniquingKeysWith: { first, _ in first })
        // Techno Layer is intentionally a patient performance technique. A
        // 16-bar version would collapse the weave into an ordinary crossover.
        let barChoices = [64, 32, 16].filter {
            $0 >= (requestedTransitionStyle?.transitionContract.minimumBars ?? 16)
        }
        var placements: [MusicalPlacement] = []
        let eventShapesByTime = Dictionary(incomingBoundaries.map { boundary in
            (boundary.time, incomingKnowledge.map {
                MusicalPlacementKnowledge.eventGeometries(incoming: $0, boundaries: [boundary])
            } ?? [])
        }, uniquingKeysWith: { first, _ in first })

        // Keep the established shapes; add at most two measured arrangement
        // shapes. In particular, do not restore the unsafe 64-bar mid-point.
        var lengthChoices = barChoices.flatMap { bars in
            (bars == 32 ? [TransitionHandoff.structuralFraction, 0.5] : [TransitionHandoff.structuralFraction])
                .map { (bars: bars, handoff: $0) }
        }
        if let incomingKnowledge, !activeEmergencyMode {
            for shape in MusicalPlacementKnowledge.eventGeometries(incoming: incomingKnowledge, boundaries: incomingBoundaries) {
                if shape.bars < 32, let requestedTransitionStyle,
                   [.technoLayer, .invisibleBlend, .mosaic].contains(requestedTransitionStyle) { continue }
                lengthChoices.append((shape.bars, shape.handoff))
            }
        }
        for (bars, handoff) in lengthChoices {

            if Task.isCancelled { return nil }
            guard permitsMixLength(bars, outgoing: outgoing) else { continue }
            let duration = Double(bars) * barDuration
            guard duration + earliest <= outgoing.duration + barDuration else { continue }
            let handoffPenalty = bars == 32 && handoff < TransitionHandoff.structuralFraction ? 0.015 : 0
            let maximumEntry = incoming.duration
                - duration * incomingRate
                - incomingPostMixSourceRunway(incomingRate: incomingRate, bars: bars)
            guard maximumEntry >= 0 else { continue }

            for outgoingBoundary in outgoingBoundaries {

                if Task.isCancelled { return nil }
                if requestedTransitionStyle == .dropSwitch,
                   outgoingBoundary.after.kind != .drop {
                    continue
                }
                let rawStart = outgoingBoundary.time - duration * handoff
                let start = alignedBarTime(rawStart, deck: outgoing, rule: .toNearestOrAwayFromZero)
                guard start >= earliest,
                      start + duration <= outgoingCompletionLimit(outgoing),
                      desiredCompletionTime.map({ start + duration >= MagicMixAutomationMath.continuousEarliestCompletion(
                        target: $0, bpm: outgoingBPM, sourceRate: outgoing.waveformPlaybackRate,
                        average: continuousDuration) }) != false,
                      latestCompletion.map({ start + duration <= $0 }) != false,
                      bestChoice || desiredCompletionTime != nil || start <= maximumWaitStart,
                      !handoffViolatesOutgoingDrop(outgoing: outgoing, handoffTime: start + duration * handoff) else { continue }

                let outgoingHeat = heatSnapshot(outgoingAudio, at: outgoingBoundary.time - beat * 0.5)
                let outgoingIntensity = MagicMixAutomationMath.heatIntensity(outgoingHeat)
                let outgoingApproach = heatSnapshot(outgoingBoundary.approach, fallback: outgoingAudio)
                let outgoingBefore = heatSnapshot(outgoingBoundary.before, fallback: outgoingAudio)
                let outgoingAfter = heatSnapshot(outgoingBoundary.after, fallback: outgoingAudio)

                for incomingBoundary in incomingBoundaries {

                    if Task.isCancelled { return nil }
                    if bars == 24 || bars == 48 {
                        guard eventShapesByTime[incomingBoundary.time]?.contains(where: {
                            $0.bars == bars && $0.handoff == handoff
                        }) == true else { continue }
                    }
                    if requestedTransitionStyle == .dropSwitch,
                       incomingBoundary.after.kind != .drop {
                        continue
                    }
                    let rawEntry = incomingBoundary.time - duration * handoff * incomingRate
                    let entry = alignedBarTime(rawEntry, deck: incoming, rule: .toNearestOrAwayFromZero)
                    guard entry >= 0, entry <= maximumEntry,
                          placementWindow?.accepts(entry: entry, span: duration * incomingRate) != false else { continue }
                    if let exitEvaluation, exitEvaluation.assess(entry: entry, bars: bars) == nil { continue }

                    let gridFit = transitionGridFit(
                        outgoing: outgoing,
                        outgoingStart: start,
                        incoming: incoming,
                        incomingStart: entry,
                        bars: bars
                    )
                    // A pair can be perfectly aligned at its first downbeat
                    // yet audibly separate later when either record has local
                    // grid movement. High-confidence severe drift is unsafe
                    // for Auto; modest drift remains available to the active
                    // phase lock but is penalized below.
                    if MixAcceptancePolicy.rejectsGrid(gridFit) {
                        continue
                    }

                    // Rounding may legally move by a fraction of a beat, but a
                    // larger discrepancy means these are not the same phrase
                    // boundary and must never be treated as a musical pair.
                    let outgoingBoundaryError = abs(start + duration * handoff - outgoingBoundary.time)
                    let incomingBoundaryError = abs(entry + duration * handoff * incomingRate - incomingBoundary.time)
                    guard outgoingBoundaryError <= beat * 0.55,
                          incomingBoundaryError <= (60 / incomingBPM) * 0.55 else { continue }

                    let vocals = vocalProfile(
                        outgoing: outgoingAudio,
                        outgoingStart: start,
                        incoming: incomingAudio,
                        incomingStart: entry,
                        duration: duration,
                        incomingRate: incomingRate
                    )
                    let vocalConflict = vocalConflictPenalty(
                        outgoing: outgoingAudio,
                        outgoingStart: start,
                        incoming: incomingAudio,
                        incomingStart: entry,
                        duration: duration,
                        incomingRate: incomingRate,
                        handoff: handoff,
                        bars: bars
                    )
                    let incomingHeat = heatSnapshot(
                        incomingAudio,
                        at: incomingBoundary.time + beat * incomingRate * 0.5
                    )
                    let followingHeat = heatSnapshot(
                        incomingAudio,
                        at: min(incomingBoundary.time + barDuration * 8 * incomingRate, incoming.duration - 0.01)
                    )
                    let incomingIntensity = MagicMixAutomationMath.heatIntensity(incomingHeat)
                    let cool = outgoingMoments[outgoingBoundary.time].flatMap { source in
                        incomingMoments[incomingBoundary.time].map { CoolMixPolicy.assess(outgoing: source, incoming: $0) }
                    }
                    let heatLift = cool?.energyDelta ?? sustainedEnergyDelta(
                        outgoing: outgoingHeat,
                        incoming: incomingHeat,
                        following: followingHeat
                    )
                    let energyFit = MixPlacementScorer.directionFit(evidence: .structure, intent: mixEnergy,
                        heatLift: heatLift, neutralDifference: incomingIntensity - outgoingIntensity, coolFit: cool?.directionFit)
                    let structuralFit = structuralPairFit(
                        outgoing: outgoingBoundary,
                        incoming: incomingBoundary,
                        outgoingDeck: outgoing,
                        incomingDeck: incoming
                    )
                    let narrativeFit = cool?.narrativeFit ?? MagicMixAutomationMath.arrangementArcFit(
                        outgoingApproach: outgoingApproach,
                        outgoingBefore: outgoingBefore,
                        outgoingAfter: outgoingAfter,
                        incomingBefore: heatSnapshot(incomingBoundary.before, fallback: incomingAudio),
                        incomingAfter: heatSnapshot(incomingBoundary.after, fallback: incomingAudio),
                        incomingSustain: heatSnapshot(incomingBoundary.sustain, fallback: incomingAudio),
                        energy: mixEnergy
                    )
                    let timbreFit = TrackIntelligenceAnalyzer.cosineSimilarity(
                        outgoingBoundary.before.embedding,
                        incomingBoundary.after.embedding
                    )
                    let lengthFit: Double = switch bars {
                    case 48, 64:
                        // A long blend is earned by real vocal space and a
                        // stable structural relationship, never selected just
                        // because 64 bars happen to fit in both files.
                        vocalConflict < 0.16 && structuralFit > 0.62 ? 1 : 0.34
                    case 32:
                        0.96
                    case 24:
                        structuralFit > 0.62 && vocalConflict < 0.22 ? 0.90 : 0.45
                    default:
                        incomingBoundary.after.kind == .drop && structuralFit > 0.70 ? 0.78 : 0.28
                    }
                    let salience = min(
                        max((outgoingBoundary.salience + incomingBoundary.salience) * 0.5, 0),
                        1
                    )
                    let targetPenalty: Double
                    if bestChoice { targetPenalty = 0 }
                    else if let desiredCompletionTime {
                        let rate = max(outgoing.waveformPlaybackRate, 0.01)
                        targetPenalty = MixCadencePolicy.penalty(
                            deviation: (start + duration - desiredCompletionTime) / rate, beatSeconds: beat / rate)
                    } else {
                        targetPenalty = min(max(start - earliest, 0) / max(barDuration * 32, 1), 1) * 0.45 * 0.12
                    }
                    let suggestionPenalty = suggestedEntryDistancePenalty(
                        entry: entry,
                        suggestion: suggestedEntryTime,
                        barDuration: 4 * 60 / incomingBPM
                    )
                    let directionShortfall: Double
                    if mixEnergy.isHeating {
                        directionShortfall = max(MagicMixAutomationMath.minimumAudibleHeatLift(from: outgoingIntensity) - heatLift, 0)
                    } else if mixEnergy == .cool {
                        directionShortfall = max(MagicMixAutomationMath.minimumAudibleCoolDrop(
                            from: cool?.outgoing.reference ?? outgoingIntensity) + heatLift, 0)
                    } else { directionShortfall = 0 }
                    var score = MixPlacementScorer.score(.init(
                        vocalSafety: 1 - vocalConflict, structuralFit: structuralFit, directionFit: energyFit,
                        narrativeFit: narrativeFit, salience: salience, timbreFit: timbreFit, lengthFit: lengthFit,
                        directionShortfall: directionShortfall, cadencePenalty: targetPenalty,
                        suggestionPenalty: suggestionPenalty, gridPenalty: transitionGridPenalty(gridFit),
                        coolAdjustment: cool?.scoreAdjustment ?? 0), evidence: .structure, intent: mixEnergy)
                    score += (outgoingBoundary.cue?.bonus(incoming: false) ?? 0)
                        + (incomingBoundary.cue?.bonus(incoming: true) ?? 0)
                    score -= routineEdgePenalty(outgoingKind: outgoingBoundary.after.kind,
                        incomingKind: incomingBoundary.after.kind, start: start, entry: entry, outgoing: outgoing, incoming: incoming)
                    score -= wholeOverlapPenalty(outgoing: outgoing, incoming: incoming, start: start, entry: entry,
                        bars: bars, handoff: handoff, incomingRate: incomingRate)
                    // Never accept a formally aligned pair whose local vocal
                    // collision is severe. The legacy fallback can still find
                    // a shorter effect-led escape if the record is difficult.
                    guard vocalConflict < MixAcceptancePolicy.maximumStructuralVocalConflict else { continue }
                    let vocalMode = vocalMixMode(for: vocals)
                    var primaryStyle = chooseStyle(
                        outgoing: outgoing,
                        incoming: incoming,
                        candidateID: candidateID,
                        vocalMode: vocalMode,
                        incomingKind: incomingBoundary.after.kind,
                        outgoingKind: outgoingBoundary.after.kind,
                        bars: bars,
                        incomingEntryTime: entry,
                        outgoingHandoffTime: start + duration * handoff
                    )
                    if primaryStyle == .dropSwitch, requestedTransitionStyle == nil,
                       incomingBoundary.after.kind != .drop {
                        primaryStyle = vocalMode == .instrumental ? .layeredBlend : .filterDissolve
                    }
                    var styles = [primaryStyle]
                    if requestedTransitionStyle == nil, let family = requestedTransitionFamily {
                        // Compare sibling choreographies for each cue pair in
                        // the existing bounded audition, not four full scans.
                        styles += family.variants.filter { style in
                            switch style {
                            case .invisibleBlend: return bars >= 32 && vocalConflict < 0.28
                            case .mosaic: return vocalMode == .instrumental && autoMosaicSuitability(
                                outgoing: outgoing, incoming: incoming, candidateID: candidateID, bars: bars) != nil
                            case .technoLayer: return bars >= 32 && vocalConflict < 0.25 && mayConsiderTechno(outgoing, incoming)
                            default: return true
                            }
                        }
                    }
                    if requestedTransitionStyle == nil, bars >= 32, vocalConflict < 0.25 {
                        styles += [.layeredBlend]
                        if mayConsiderTechno(outgoing, incoming) { styles += [.technoLayer] }
                    }
                    if requestedTransitionStyle == nil,
                       (outgoingBoundary.cue?.isSavedLoop == true ||
                        (vocalConflict < 0.22 && bars <= 32 && (gridFit?.confidence ?? 0) >= 0.70
                         && incomingBoundary.after.kind == .drop)),
                       primaryStyle != .loopOut {
                        styles.append(.loopOut)
                    }
                    // Auto also auditions a long, nearly invisible blend when
                    // the records offer enough vocal space. It is selected on
                    // measured overlap quality, not by random style rotation.
                    if requestedTransitionStyle == nil,
                       bars >= 32,
                       vocalConflict < 0.28,
                       primaryStyle != .invisibleBlend {
                        styles.append(.invisibleBlend)
                    }
                    for style in Set(styles).filter({ permitsStyle($0) }).sorted(by: { $0.rawValue < $1.rawValue }) {
                        guard style != .echoCut || EchoCutEnvelope.supportsNormalApproach(bars: bars, handoff: handoff) else { continue }
                        let windows = overlapWindows(outgoing: outgoing, start: start, entry: entry, bars: bars, incomingRate: incomingRate)
                        if bassPatternGateRejects(outgoing: outgoing, incoming: incoming, bars: bars, style: style,
                                                  outgoingWindow: windows?.outgoing, incomingWindow: windows?.incoming) { continue }
                        let bassPenalty = bassPatternPenalty(outgoing: outgoing, incoming: incoming, bars: bars, style: style,
                                                             outgoingWindow: windows?.outgoing, incomingWindow: windows?.incoming)
                        let musicalAdjustment = outgoingKnowledge.flatMap { source in incomingKnowledge.map { destination in
                            MusicalPlacementKnowledge.assess(outgoing: source, incoming: destination,
                                outgoingGenre: outgoing.genre, incomingGenre: incoming.genre, start: start, entry: entry,
                                bars: bars, handoff: handoff, style: style, intent: mixEnergy).adjustment
                        } } ?? 0
                        placements.append(MusicalPlacement(
                            bars: bars,
                            start: start,
                            entry: entry,
                            handoff: handoff,
                            outgoingKind: outgoingBoundary.after.kind,
                            incomingKind: incomingBoundary.after.kind,
                            style: style,
                            vocals: vocals,
                            heatLift: heatLift,
                            score: score - handoffPenalty - bassPenalty + musicalAdjustment + (requestedTransitionStyle == nil && [.technoLayer, .layeredBlend, .invisibleBlend, .mosaic].contains(style)
                                ? PatientBlendOpportunity.bonus(bars: bars, recent: recentBlendBars, vocalConflict: vocalConflict) : 0)
                                + (strategy?.placementBonus(style: style, bars: bars, candidateType: .structural) ?? 0),
                            musicalAdjustment: musicalAdjustment
                        ))
                    }
                }
            }
        }
        // Anchored candidate types join the same ranking and audition.
        placements += breakdownSwapPlacements(outgoing: outgoing, incoming: incoming, candidateID: candidateID,
            suggestedEntryTime: suggestedEntryTime, desiredCompletionTime: desiredCompletionTime, exitEvaluation: exitEvaluation)
        placements += postDropExitPlacements(outgoing: outgoing, incoming: incoming, candidateID: candidateID,
            suggestedEntryTime: suggestedEntryTime, desiredCompletionTime: desiredCompletionTime, exitEvaluation: exitEvaluation)

        // Only render-predict the strongest metadata candidates. This keeps
        // planning bounded while ensuring the winner is the best *combined*
        // overlap, not merely the best pair of isolated phrase labels.
        // Off-phrase pairs cannot pass audition. They must not consume the
        // limited audition slots or bias the wait penalty against later cues.
        MixHandoffRules.retainAligned(&placements, outgoing: outgoing.beatGridMap, incoming: incoming.beatGridMap)
        var earliestOpportunity = placements.map(\.start).min() ?? earliest
        func placementRank(_ placement: MusicalPlacement) -> Double {
            placement.score
                + MixQualityPolicy.doubleHeatPlacementBonus(delta: placement.heatLift, intent: mixEnergy)
                - (bestChoice ? BestMixOpportunity.waitingCost(start: placement.start, earliest: earliestOpportunity,
                    rate: outgoing.waveformPlaybackRate, bpm: outgoingBPM, conservative: conservativeChoice) : 0)
        }
        let rankedPlacements = placements.sorted(by: { placementRank($0) > placementRank($1) })
        // Keep two representatives of each style/length/candidate type before
        // filling the remaining slots by score. Closely spaced phrase
        // alternatives must not crowd every 64-bar/layered option, or every
        // anchored breakdown swap, out of the bounded audition.
        var groups: [String: Int] = [:]
        var retainedIndices = PatientBlendOpportunity.retainedIndices(lengths: rankedPlacements.map(\.bars), limit: 3)
        // Anchored types keep their two best seats before locations fill the
        // audition; a boundary-rich pair can otherwise crowd them out entirely.
        for index in Self.anchoredRepresentatives(types: rankedPlacements.map(\.candidateType), limitPerType: 2) {
            if !retainedIndices.contains(index) { retainedIndices.append(index) }
        }
        for index in MusicalPlacementKnowledge.locationRepresentatives(starts: rankedPlacements.map(\.start),
            entries: rankedPlacements.map(\.entry), sourceBar: barDuration, incomingBar: 240 / incomingBPM) {
            if !retainedIndices.contains(index) { retainedIndices.append(index) }
        }
        for index in retainedIndices {
            let placement = rankedPlacements[index]
            groups["\(placement.style.rawValue)-\(placement.bars)-\(placement.candidateType.rawValue)", default: 0] += 1
        }
        for (index, placement) in rankedPlacements.enumerated() {
            if Task.isCancelled { return nil }
            let key = "\(placement.style.rawValue)-\(placement.bars)-\(placement.candidateType.rawValue)"
            if !retainedIndices.contains(index), groups[key, default: 0] < 2, retainedIndices.count < 36 {
                retainedIndices.append(index); groups[key, default: 0] += 1
            }
        }
        let alreadyRetained = Set(retainedIndices)
        retainedIndices += rankedPlacements.indices.filter { !alreadyRetained.contains($0) }
            .prefix(max(36 - retainedIndices.count, 0))
        let auditioned = retainedIndices.map { rankedPlacements[$0] }
            .compactMap { auditionedPlacement($0, outgoing: outgoing, incoming: incoming) }
        let safe = introEntryCapped(auditioned.filter {
            ($0.admissionScore ?? $0.score) >= MixAcceptancePolicy.structuralPlacementScore
        }, outgoing: outgoing)
        earliestOpportunity = safe.map(\.start).min() ?? earliestOpportunity
        collect?(safe.sorted { placementRank($0) > placementRank($1) })
        return safe.max(by: { placementRank($0) < placementRank($1) })
    }

    /// Finds a long-form mix without pretending that a uniform techno record
    /// contains a pop-style verse/drop boundary. Every candidate still starts
    /// and hands bass over on the analyzed bar grid, but the musical evidence
    /// is groove stability, compatible texture and sustained vocal space across
    /// the complete overlap.
    func technoGridPlacement(
        outgoing: MixPlanningDeck,
        incoming: MixPlanningDeck,
        suggestedEntryTime: TimeInterval?,
        desiredCompletionTime: TimeInterval?,
        exitEvaluation: IncomingExitEvaluation?,
        collect: (([MusicalPlacement]) -> Void)? = nil
    ) -> MusicalPlacement? {
        guard let outgoingAudio = outgoing.audioIntelligence,
              let incomingAudio = incoming.audioIntelligence,
              outgoingAudio.isCurrent,
              incomingAudio.isCurrent,
              let outgoingBPM = outgoing.bpm, outgoingBPM > 0,
              let incomingBPM = incoming.bpm, incomingBPM > 0 else { return nil }

        let beat = 60 / outgoingBPM
        let barDuration = beat * 4
        let incomingBarDuration = 4 * 60 / incomingBPM
        let outgoingKnowledge = screeningOutgoingKnowledge ?? MusicalPlacementKnowledge.Timeline(outgoing)
        let incomingKnowledge = MusicalPlacementKnowledge.Timeline(incoming)
        let incomingCueHints = cueHints(for: incoming)
        let incomingRate = outgoingBPM / incomingBPM
        let handoff = TransitionHandoff.structuralFraction
        let earliest = alignedBarTime(earliestMusicalStart(outgoing, beat: beat), deck: outgoing, rule: .up)
        let latestCompletion = cadenceDeadline(outgoing: outgoing, desiredCompletion: desiredCompletionTime)
        let latestWithoutTarget = alignedBarTime(
            outgoing.currentTime + barDuration * 32,
            deck: outgoing,
            rule: .down
        )
        let barChoices = mixEnergy.isHeating ? [32, 64] : [64, 32]
        var placements: [MusicalPlacement] = []
        let strategy = strategyProfile(outgoing: outgoing, incoming: incoming)
        let coolOutgoing = mixEnergy == .cool ? CoolMixPolicy.Timeline(audio: outgoingAudio, bpm: outgoingBPM) : nil
        let coolIncoming = mixEnergy == .cool ? CoolMixPolicy.Timeline(audio: incomingAudio, bpm: incomingBPM) : nil
        var outgoingMoments: [Double: CoolMixPolicy.Moment] = [:]
        var incomingMoments: [Double: CoolMixPolicy.Moment] = [:]

        for bars in barChoices {

            if Task.isCancelled { return nil }
            guard permitsMixLength(bars, outgoing: outgoing) else { continue }
            let duration = Double(bars) * barDuration
            let maximumStart = alignedBarTime(
                min(outgoingCompletionLimit(outgoing), latestCompletion ?? outgoing.duration) - duration,
                deck: outgoing,
                rule: .down
            )
            guard maximumStart >= earliest else { continue }
            let latestStart = desiredCompletionTime == nil && !bestChoice
                ? min(maximumStart, latestWithoutTarget)
                : maximumStart
            let maximumEntry = incoming.duration
                - duration * incomingRate
                - incomingPostMixSourceRunway(incomingRate: incomingRate, bars: bars)
            guard maximumEntry >= 0 else { continue }
            let entryLimit = min(maximumEntry, max(incoming.duration * 0.48, incomingBarDuration * 16))

            var entries: [TimeInterval] = []
            var entry = max(alignedBarTime(0, deck: incoming, rule: .up), 0)
            while entry <= entryLimit + 0.001 {
                entries.append(entry)
                entry += incomingBarDuration * 8
            }
            if let suggestedEntryTime {
                let aligned = alignedBarTime(
                    suggestedEntryTime,
                    deck: incoming,
                    rule: .toNearestOrAwayFromZero
                )
                if aligned >= 0, aligned <= maximumEntry { entries.append(aligned) }
            }
            entries += MixCueHints.entryTimes(
                hints: incomingCueHints, sourceDuration: duration * incomingRate,
                handoff: handoff, maximum: maximumEntry
            ).map { alignedBarTime($0, deck: incoming, rule: .toNearestOrAwayFromZero) }
                .filter { $0 >= 0 && $0 <= maximumEntry }
            entries = Array(Set(entries)).sorted()
            if let exitEvaluation { entries = entries.filter { exitEvaluation.assess(entry: $0, bars: bars) != nil } }
            guard !entries.isEmpty else { continue }

            let cadenceStart = desiredCompletionTime.map {
                MagicMixAutomationMath.continuousEarliestCompletion(target: $0,
                    bpm: outgoingBPM, sourceRate: outgoing.waveformPlaybackRate, average: continuousDuration) - duration
            } ?? earliest
            var start = alignedBarTime(max(earliest, cadenceStart), deck: outgoing, rule: .up)
            while start <= latestStart + 0.001 {
                if Task.isCancelled { return nil }
                // Walk bar by bar until the handoff clears the drop guard, then
                // resume phrase steps from there so the grid locks to legal
                // handoffs rather than to wherever the record happened to be.
                if handoffViolatesOutgoingDrop(outgoing: outgoing, handoffTime: start + duration * handoff) {
                    start += barDuration; continue
                }
                for entry in entries {
                    if Task.isCancelled { return nil }
                    // Build 324: the bass rules see the actual overlap, so a
                    // bass-free passage is not rejected before it is examined.
                    let windows = overlapWindows(outgoing: outgoing, start: start, entry: entry, bars: bars, incomingRate: incomingRate)
                    if bassPatternGateRejects(outgoing: outgoing, incoming: incoming, bars: bars, style: .technoLayer,
                                              outgoingWindow: windows?.outgoing, incomingWindow: windows?.incoming) { continue }
                    let bassPenalty = bassPatternPenalty(outgoing: outgoing, incoming: incoming, bars: bars, style: .technoLayer,
                                                         outgoingWindow: windows?.outgoing, incomingWindow: windows?.incoming)
                    let gridFit = transitionGridFit(
                        outgoing: outgoing,
                        outgoingStart: start,
                        incoming: incoming,
                        incomingStart: entry,
                        bars: bars
                    )
                    if MixAcceptancePolicy.rejectsGrid(gridFit) {
                        continue
                    }
                    let vocals = vocalProfile(
                        outgoing: outgoingAudio,
                        outgoingStart: start,
                        incoming: incomingAudio,
                        incomingStart: entry,
                        duration: duration,
                        incomingRate: incomingRate
                    )
                    let vocalConflict = vocalConflictPenalty(
                        outgoing: outgoingAudio,
                        outgoingStart: start,
                        incoming: incomingAudio,
                        incomingStart: entry,
                        duration: duration,
                        incomingRate: incomingRate,
                        handoff: handoff,
                        bars: bars
                    )
                    let vocalLimit = requestedTransitionStyle == .technoLayer ? 0.55 : 0.34
                    guard vocalConflict < vocalLimit else { continue }

                    let sampleCount = bars >= 64 ? 32 : 20
                    var energyDifference = 0.0
                    var densityDifference = 0.0
                    var bassDifference = 0.0
                    var minimumDensity = 1.0
                    var maximumVocal = 0.0
                    var movement = 0.0
                    var previousOutgoing: MagicMixHeatSnapshot?
                    var previousIncoming: MagicMixHeatSnapshot?
                    for sample in 0..<sampleCount {
                        let fraction = (Double(sample) + 0.5) / Double(sampleCount)
                        let outgoingTime = start + duration * fraction
                        let incomingTime = entry + duration * fraction * incomingRate
                        let outgoingSnapshot = heatSnapshot(outgoingAudio, at: outgoingTime)
                        let incomingSnapshot = heatSnapshot(incomingAudio, at: incomingTime)
                        energyDifference += abs(outgoingSnapshot.energy - incomingSnapshot.energy)
                        densityDifference += abs(
                            outgoingSnapshot.rhythmicDensity - incomingSnapshot.rhythmicDensity
                        )
                        bassDifference += abs(outgoingSnapshot.bassWeight - incomingSnapshot.bassWeight)
                        minimumDensity = min(
                            minimumDensity,
                            outgoingSnapshot.rhythmicDensity,
                            incomingSnapshot.rhythmicDensity
                        )
                        maximumVocal = max(
                            maximumVocal,
                            vocalScore(outgoingAudio, at: outgoingTime),
                            vocalScore(incomingAudio, at: incomingTime)
                        )
                        if let previousOutgoing, let previousIncoming {
                            movement += abs(outgoingSnapshot.energy - previousOutgoing.energy)
                                + abs(incomingSnapshot.energy - previousIncoming.energy)
                                + 0.6 * abs(
                                    outgoingSnapshot.rhythmicDensity - previousOutgoing.rhythmicDensity
                                )
                                + 0.6 * abs(
                                    incomingSnapshot.rhythmicDensity - previousIncoming.rhythmicDensity
                                )
                        }
                        previousOutgoing = outgoingSnapshot
                        previousIncoming = incomingSnapshot
                    }
                    let sampleScale = Double(sampleCount)
                    let textureFit = MagicMixAutomationMath.technoLayerFit(
                        tempoDifference: abs((outgoing.effectiveBPM ?? outgoingBPM) / incomingBPM - 1),
                        energyDifference: energyDifference / sampleScale,
                        densityDifference: densityDifference / sampleScale,
                        minimumDensity: minimumDensity,
                        bassDifference: bassDifference / sampleScale,
                        maximumVocalPresence: maximumVocal
                    )
                    let stability = exp(-movement / Double(max(sampleCount - 1, 1)) / 0.15)
                    let outgoingHandoffTime = start + duration * handoff
                    let incomingHandoffTime = entry + duration * handoff * incomingRate
                    let outgoingHeat = heatSnapshot(outgoingAudio, at: outgoingHandoffTime - beat * 0.5)
                    let incomingHeat = heatSnapshot(incomingAudio, at: incomingHandoffTime)
                    let followingHeat = heatSnapshot(
                        incomingAudio,
                        at: min(incomingHandoffTime + incomingBarDuration * 8, incoming.duration - 0.01)
                    )
                    if mixEnergy == .cool {
                        if outgoingMoments[outgoingHandoffTime] == nil { outgoingMoments[outgoingHandoffTime] = coolOutgoing?.moment(at: outgoingHandoffTime) }
                        if incomingMoments[incomingHandoffTime] == nil { incomingMoments[incomingHandoffTime] = coolIncoming?.moment(at: incomingHandoffTime) }
                    }
                    let cool = outgoingMoments[outgoingHandoffTime].flatMap { source in
                        incomingMoments[incomingHandoffTime].map { CoolMixPolicy.assess(outgoing: source, incoming: $0) }
                    }
                    let heatLift = cool?.energyDelta ?? sustainedEnergyDelta(
                        outgoing: outgoingHeat,
                        incoming: incomingHeat,
                        following: followingHeat
                    )
                    let directionFit = MixPlacementScorer.directionFit(evidence: .texture, intent: mixEnergy,
                        heatLift: heatLift, neutralDifference: heatLift, coolFit: cool?.directionFit)
                    let targetPenalty = bestChoice ? 0 : desiredCompletionTime.map {
                        let rate = max(outgoing.waveformPlaybackRate, 0.01)
                        return MixCadencePolicy.penalty(deviation: (start + duration - $0) / rate, beatSeconds: beat / rate)
                    } ?? min(max(start - earliest, 0) / max(barDuration * 32, 1), 1) * 0.35 * 0.11
                    let suggestionPenalty = suggestedEntryDistancePenalty(
                        entry: entry,
                        suggestion: suggestedEntryTime,
                        barDuration: incomingBarDuration
                    )
                    let lengthFit = bars == 64 ? 1.0 : 0.88
                    let score = MixPlacementScorer.score(.init(
                        vocalSafety: 1 - vocalConflict, directionFit: directionFit, lengthFit: lengthFit,
                        textureFit: textureFit, stability: stability, cadencePenalty: targetPenalty,
                        suggestionPenalty: suggestionPenalty, gridPenalty: transitionGridPenalty(gridFit),
                        coolAdjustment: cool?.scoreAdjustment ?? 0), evidence: .texture, intent: mixEnergy)
                        + (requestedTransitionStyle == nil ? PatientBlendOpportunity.bonus(bars: bars, recent: recentBlendBars, vocalConflict: vocalConflict) : 0)
                        + max(
                            MixCueHints.bonus(at: entry, hints: incomingCueHints, beat: beat * incomingRate, incoming: true),
                            MixCueHints.bonus(at: incomingHandoffTime, hints: incomingCueHints, beat: beat * incomingRate, incoming: true)
                        )
                        - routineEdgePenalty(outgoingKind: nil, incomingKind: nil,
                            start: start, entry: entry, outgoing: outgoing, incoming: incoming)
                        - wholeOverlapPenalty(outgoing: outgoing, incoming: incoming, start: start, entry: entry,
                            bars: bars, handoff: handoff, incomingRate: incomingRate)
                        - bassPenalty
                        + (strategy?.placementBonus(style: .technoLayer, bars: bars, candidateType: .technoGrid) ?? 0)
                    let musicalAdjustment = outgoingKnowledge.flatMap { source in incomingKnowledge.map { destination in
                        MusicalPlacementKnowledge.assess(outgoing: source, incoming: destination,
                            outgoingGenre: outgoing.genre, incomingGenre: incoming.genre, start: start, entry: entry,
                            bars: bars, handoff: handoff, style: .technoLayer, intent: mixEnergy).adjustment
                    } } ?? 0
                    placements.append(MusicalPlacement(
                        bars: bars,
                        start: start,
                        entry: entry,
                        handoff: handoff,
                        outgoingKind: phraseProfile(outgoingAudio, at: outgoingHandoffTime)?.kind ?? .verse,
                        incomingKind: phraseProfile(incomingAudio, at: incomingHandoffTime)?.kind ?? .verse,
                        style: .technoLayer,
                        vocals: vocals,
                        heatLift: heatLift,
                        score: score + musicalAdjustment,
                        musicalAdjustment: musicalAdjustment,
                        candidateType: .technoGrid
                    ))
                }
                start += barDuration * 8
            }
        }

        MixHandoffRules.retainAligned(&placements, outgoing: outgoing.beatGridMap, incoming: incoming.beatGridMap)
        var earliestOpportunity = placements.map(\.start).min() ?? earliest
        func energyRank(_ placement: MusicalPlacement) -> Double {
            placement.score + MixQualityPolicy.doubleHeatPlacementBonus(delta: placement.heatLift, intent: mixEnergy)
                - (bestChoice ? BestMixOpportunity.waitingCost(start: placement.start, earliest: earliestOpportunity,
                    rate: outgoing.waveformPlaybackRate, bpm: outgoingBPM, conservative: conservativeChoice) : 0)
        }
        let ranked = placements.sorted(by: { energyRank($0) > energyRank($1) })
        var retained = MusicalPlacementKnowledge.locationRepresentatives(starts: ranked.map(\.start),
            entries: ranked.map(\.entry), sourceBar: barDuration, incomingBar: incomingBarDuration)
        for index in PatientBlendOpportunity.retainedIndices(lengths: ranked.map(\.bars), limit: 24) {
            if !retained.contains(index), retained.count < 24 { retained.append(index) }
        }
        let auditioned = retained
            .map { ranked[$0] }
            .compactMap { auditionedPlacement($0, outgoing: outgoing, incoming: incoming) }
        let minimumScore = requestedTransitionStyle == .technoLayer
            ? MixAcceptancePolicy.structuralPlacementScore : MixAcceptancePolicy.automaticTechnoPlacementScore
        let safe = introEntryCapped(auditioned.filter {
            ($0.admissionScore ?? $0.score) >= minimumScore
        }, outgoing: outgoing)
        earliestOpportunity = safe.map(\.start).min() ?? earliestOpportunity
        collect?(safe.sorted { energyRank($0) > energyRank($1) })
        return safe.max(by: { energyRank($0) < energyRank($1) })
    }
}
