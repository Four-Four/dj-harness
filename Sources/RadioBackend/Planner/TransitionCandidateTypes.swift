// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Anchored candidate types. The handoff lands on a named moment of the
/// outgoing record (the start of a breakdown, or the bars just after a drop)
/// paired with a fitting moment in the incoming record. They join the same
/// bounded audition as paired boundaries and carry a bonus comparable to the
/// structural lift a drop on the handoff already earns.
extension MixPlanner {
    static let anchoredCandidateBonus = 0.09

    /// Indices (in rank order) of the first `limitPerType` placements of each
    /// anchored candidate type, so the bounded audition always hears them.
    static func anchoredRepresentatives(types: [MixCandidateType], limitPerType: Int) -> [Int] {
        guard limitPerType > 0 else { return [] }
        var counts: [MixCandidateType: Int] = [:]
        var indices: [Int] = []
        for (index, type) in types.enumerated() where type == .breakdownSwap || type == .postDropExit {
            guard counts[type, default: 0] < limitPerType else { continue }
            counts[type, default: 0] += 1
            indices.append(index)
        }
        return indices
    }

    struct HandoffAnchor {
        let boundary: StructuralBoundary
        /// Added to the label-based pair fit when the moment's meaning is
        /// known better than its label (a breakdown whose drop is imminent).
        var structuralFitAdjustment: Double = 0
    }

    func anchor(_ deck: MixPlanningDeck, at time: TimeInterval, structuralFitAdjustment: Double = 0) -> HandoffAnchor? {
        guard let audio = deck.audioIntelligence, let bpm = deck.bpm, bpm > 0,
              time.isFinite, time >= 0, time < deck.duration else { return nil }
        let beat = 60 / bpm
        guard let before = audio.phrase(at: max(time - beat / 2, 0)), let after = audio.phrase(at: time) else { return nil }
        let contrast = abs(after.energy - before.energy) * 2 + (after.kind != before.kind ? 0.35 : 0)
        let boundary = StructuralBoundary(time: time,
            approach: audio.phrase(at: max(time - beat * 32, 0)) ?? before,
            before: before, after: after,
            sustain: audio.phrase(at: min(time + beat * 32, deck.duration - 0.01)) ?? after,
            salience: min(max(contrast, 0.25), 1))
        return HandoffAnchor(boundary: boundary, structuralFitAdjustment: structuralFitAdjustment)
    }

    /// Breakdown starts from the phrase labels (consecutive breakdown sections
    /// are one breakdown), plus stem-detected ones when `.stemStructure` is on
    /// and the record has been separated.
    func outgoingBreakdownStarts(_ deck: MixPlanningDeck) -> [TimeInterval] {
        var times = musicalEvents(deck).filter { $0.kind == .breakdown }.map(\.start)
        if experimental.contains(.stemStructure), let structure = deck.stemDerived?.structure {
            let beat = 60 / max(deck.bpm ?? 120, 1)
            for region in structure.breakdowns where !times.contains(where: { abs($0 - region.start) < beat }) {
                times.append(region.start)
            }
        }
        return times.sorted()
    }

    /// Swap into the outgoing's breakdown (`.breakdownSwap`): the bass hands
    /// over as the outgoing enters a breakdown, with the incoming either in
    /// its own breakdown whose drop arrives 8–32 bars later, or just past one
    /// of its drops.
    func breakdownSwapPlacements(
        outgoing: MixPlanningDeck, incoming: MixPlanningDeck, candidateID: String,
        suggestedEntryTime: TimeInterval?, desiredCompletionTime: TimeInterval?,
        exitEvaluation: IncomingExitEvaluation?
    ) -> [MusicalPlacement] {
        guard experimental.contains(.breakdownSwap), let incomingBPM = incoming.bpm, incomingBPM > 0 else { return [] }
        let incomingBar = 240 / incomingBPM
        let outgoingAnchors = outgoingBreakdownStarts(outgoing).compactMap {
            anchor(outgoing, at: alignedBarTime($0, deck: outgoing, rule: .toNearestOrAwayFromZero))
        }
        guard !outgoingAnchors.isEmpty else { return [] }
        var breakdownAnchors: [HandoffAnchor] = []
        var postDropAnchors: [HandoffAnchor] = []
        let incomingEvents = musicalEvents(incoming)
        let drops = incomingEvents.filter { $0.kind == .drop }
        for breakdown in incomingEvents where breakdown.kind == .breakdown {
            let time = alignedBarTime(breakdown.start, deck: incoming, rule: .toNearestOrAwayFromZero)
            guard let drop = drops.first(where: { $0.start > time }) else { continue }
            let leadBars = (drop.start - time) / incomingBar
            guard leadBars >= 8 - 0.01, leadBars <= 32 + 0.01 else { continue }
            // Two breakdowns pair only because the incoming's drop is on its
            // way: undo the label penalty and credit the approach like a build.
            if let value = anchor(incoming, at: time, structuralFitAdjustment: mixEnergy == .cool ? 0 : 0.42) {
                breakdownAnchors.append(value)
            }
        }
        for drop in drops {
            let time = alignedBarTime(drop.end, deck: incoming, rule: .toNearestOrAwayFromZero)
            guard time <= incoming.duration - incomingBar * 8, let value = anchor(incoming, at: time) else { continue }
            postDropAnchors.append(value)
        }
        var placements = anchoredPlacements(outgoing: outgoing, incoming: incoming, candidateID: candidateID,
            outgoingAnchors: outgoingAnchors, incomingAnchors: breakdownAnchors, type: .breakdownSwap,
            suggestedEntryTime: suggestedEntryTime, desiredCompletionTime: desiredCompletionTime,
            exitEvaluation: exitEvaluation, vocalLimit: 0.30)
        placements += anchoredPlacements(outgoing: outgoing, incoming: incoming, candidateID: candidateID,
            outgoingAnchors: outgoingAnchors, incomingAnchors: postDropAnchors, type: .breakdownSwap,
            suggestedEntryTime: suggestedEntryTime, desiredCompletionTime: desiredCompletionTime,
            exitEvaluation: exitEvaluation, vocalLimit: MixAcceptancePolicy.maximumStructuralVocalConflict)
        return placements
    }

    /// Exit just after the drop (`.postDropExit`): handoff 0–4 bars after an
    /// outgoing drop ends, paired with any incoming structural change. Two
    /// adjacent drop sections are one drop with one end.
    func postDropExitPlacements(
        outgoing: MixPlanningDeck, incoming: MixPlanningDeck, candidateID: String,
        suggestedEntryTime: TimeInterval?, desiredCompletionTime: TimeInterval?,
        exitEvaluation: IncomingExitEvaluation?
    ) -> [MusicalPlacement] {
        guard experimental.contains(.postDropExit), let bpm = outgoing.bpm, bpm > 0 else { return [] }
        let bar = 240 / bpm
        var outgoingAnchors: [HandoffAnchor] = []
        for drop in musicalEvents(outgoing) where drop.kind == .drop {
            for offsetBars in [0.0, 4.0] {
                let time = alignedBarTime(drop.end + offsetBars * bar, deck: outgoing, rule: .toNearestOrAwayFromZero)
                guard time >= drop.end - bar * 0.5, time <= drop.end + bar * 4.5, time < outgoing.duration - bar,
                      !outgoingAnchors.contains(where: { abs($0.boundary.time - time) < bar * 0.5 }),
                      let value = anchor(outgoing, at: time) else { continue }
                outgoingAnchors.append(value)
            }
        }
        guard !outgoingAnchors.isEmpty else { return [] }
        let incomingAnchors = structuralBoundaries(for: incoming).map { HandoffAnchor(boundary: $0) }
        return anchoredPlacements(outgoing: outgoing, incoming: incoming, candidateID: candidateID,
            outgoingAnchors: outgoingAnchors, incomingAnchors: incomingAnchors, type: .postDropExit,
            suggestedEntryTime: suggestedEntryTime, desiredCompletionTime: desiredCompletionTime,
            exitEvaluation: exitEvaluation, vocalLimit: MixAcceptancePolicy.maximumStructuralVocalConflict)
    }

    /// Shared body for anchored types. Mirrors the paired-boundary gates
    /// (runway, cadence, grid drift, boundary error, vocal conflict) and the
    /// structural evidence profile so these candidates rank on equal terms.
    func anchoredPlacements(
        outgoing: MixPlanningDeck, incoming: MixPlanningDeck, candidateID: String,
        outgoingAnchors: [HandoffAnchor], incomingAnchors: [HandoffAnchor], type: MixCandidateType,
        suggestedEntryTime: TimeInterval?, desiredCompletionTime: TimeInterval?,
        exitEvaluation: IncomingExitEvaluation?, vocalLimit: Double
    ) -> [MusicalPlacement] {
        guard !outgoingAnchors.isEmpty, !incomingAnchors.isEmpty,
              let outgoingAudio = outgoing.audioIntelligence, let incomingAudio = incoming.audioIntelligence,
              outgoingAudio.isCurrent, incomingAudio.isCurrent,
              let outgoingBPM = outgoing.bpm, outgoingBPM > 0,
              let incomingBPM = incoming.bpm, incomingBPM > 0 else { return [] }
        let beat = 60 / outgoingBPM
        let barDuration = beat * 4
        let incomingRate = outgoingBPM / incomingBPM
        let rate = max(outgoing.waveformPlaybackRate, 0.01)
        let earliest = alignedBarTime(earliestMusicalStart(outgoing, beat: beat), deck: outgoing, rule: .up)
        let latestCompletion = cadenceDeadline(outgoing: outgoing, desiredCompletion: desiredCompletionTime)
        let maximumWaitStart = alignedBarTime(outgoing.currentTime + barDuration * 32, deck: outgoing, rule: .down)
        let outgoingKnowledge = screeningOutgoingKnowledge ?? MusicalPlacementKnowledge.Timeline(outgoing)
        let incomingKnowledge = MusicalPlacementKnowledge.Timeline(incoming)
        let strategy = strategyProfile(outgoing: outgoing, incoming: incoming)
        let coolOutgoing = mixEnergy == .cool ? CoolMixPolicy.Timeline(audio: outgoingAudio, bpm: outgoingBPM) : nil
        let coolIncoming = mixEnergy == .cool ? CoolMixPolicy.Timeline(audio: incomingAudio, bpm: incomingBPM) : nil
        let patientOnly = [.technoLayer, .invisibleBlend, .mosaic].contains(requestedTransitionStyle)
        let lengthChoices: [(bars: Int, handoff: Double)] = patientOnly
            ? [(64, TransitionHandoff.structuralFraction), (32, TransitionHandoff.structuralFraction)]
            : [(64, TransitionHandoff.structuralFraction), (32, TransitionHandoff.structuralFraction), (32, 0.5), (16, TransitionHandoff.structuralFraction)]
        var placements: [MusicalPlacement] = []

        for (bars, handoff) in lengthChoices {
            if Task.isCancelled { return placements }
            guard permitsMixLength(bars, outgoing: outgoing) else { continue }
            let duration = Double(bars) * barDuration
            let handoffPenalty = bars == 32 && handoff < TransitionHandoff.structuralFraction ? 0.015 : 0
            let maximumEntry = incoming.duration - duration * incomingRate
                - incomingPostMixSourceRunway(incomingRate: incomingRate, bars: bars)
            guard maximumEntry >= 0 else { continue }

            for source in outgoingAnchors {
                let start = alignedBarTime(source.boundary.time - duration * handoff, deck: outgoing, rule: .toNearestOrAwayFromZero)
                let handoffTime = start + duration * handoff
                guard start >= earliest,
                      start + duration <= outgoingCompletionLimit(outgoing),
                      desiredCompletionTime.map({ start + duration >= MagicMixAutomationMath.continuousEarliestCompletion(
                        target: $0, bpm: outgoingBPM, sourceRate: outgoing.waveformPlaybackRate,
                        average: continuousDuration) }) != false,
                      latestCompletion.map({ start + duration <= $0 }) != false,
                      bestChoice || desiredCompletionTime != nil || start <= maximumWaitStart,
                      abs(handoffTime - source.boundary.time) <= beat * 0.55,
                      !handoffViolatesOutgoingDrop(outgoing: outgoing, handoffTime: handoffTime) else { continue }
                let outgoingHeat = heatSnapshot(outgoingAudio, at: source.boundary.time - beat * 0.5)
                let outgoingIntensity = MagicMixAutomationMath.heatIntensity(outgoingHeat)

                for destination in incomingAnchors {
                    if Task.isCancelled { return placements }
                    let entry = alignedBarTime(destination.boundary.time - duration * handoff * incomingRate,
                        deck: incoming, rule: .toNearestOrAwayFromZero)
                    guard entry >= 0, entry <= maximumEntry,
                          abs(entry + duration * handoff * incomingRate - destination.boundary.time) <= (60 / incomingBPM) * 0.55 else { continue }
                    if let exitEvaluation, exitEvaluation.assess(entry: entry, bars: bars) == nil { continue }
                    let gridFit = transitionGridFit(outgoing: outgoing, outgoingStart: start,
                        incoming: incoming, incomingStart: entry, bars: bars)
                    if MixAcceptancePolicy.rejectsGrid(gridFit) { continue }

                    let vocals = vocalProfile(outgoing: outgoingAudio, outgoingStart: start,
                        incoming: incomingAudio, incomingStart: entry, duration: duration, incomingRate: incomingRate)
                    let vocalConflict = vocalConflictPenalty(outgoing: outgoingAudio, outgoingStart: start,
                        incoming: incomingAudio, incomingStart: entry, duration: duration,
                        incomingRate: incomingRate, handoff: handoff, bars: bars)
                    guard vocalConflict < min(vocalLimit, MixAcceptancePolicy.maximumStructuralVocalConflict) else { continue }

                    let incomingHeat = heatSnapshot(incomingAudio, at: destination.boundary.time + beat * incomingRate * 0.5)
                    let followingHeat = heatSnapshot(incomingAudio,
                        at: min(destination.boundary.time + barDuration * 8 * incomingRate, incoming.duration - 0.01))
                    let incomingIntensity = MagicMixAutomationMath.heatIntensity(incomingHeat)
                    let cool = coolOutgoing?.moment(at: source.boundary.time).flatMap { sourceMoment in
                        coolIncoming?.moment(at: destination.boundary.time).map {
                            CoolMixPolicy.assess(outgoing: sourceMoment, incoming: $0)
                        }
                    }
                    let heatLift = cool?.energyDelta ?? sustainedEnergyDelta(
                        outgoing: outgoingHeat, incoming: incomingHeat, following: followingHeat)
                    let energyFit = MixPlacementScorer.directionFit(evidence: .structure, intent: mixEnergy,
                        heatLift: heatLift, neutralDifference: incomingIntensity - outgoingIntensity, coolFit: cool?.directionFit)
                    let structuralFit = min(max(structuralPairFit(outgoing: source.boundary, incoming: destination.boundary,
                        outgoingDeck: outgoing, incomingDeck: incoming)
                        + source.structuralFitAdjustment + destination.structuralFitAdjustment, 0), 1)
                    let narrativeFit = cool?.narrativeFit ?? MagicMixAutomationMath.arrangementArcFit(
                        outgoingApproach: heatSnapshot(source.boundary.approach, fallback: outgoingAudio),
                        outgoingBefore: heatSnapshot(source.boundary.before, fallback: outgoingAudio),
                        outgoingAfter: heatSnapshot(source.boundary.after, fallback: outgoingAudio),
                        incomingBefore: heatSnapshot(destination.boundary.before, fallback: incomingAudio),
                        incomingAfter: heatSnapshot(destination.boundary.after, fallback: incomingAudio),
                        incomingSustain: heatSnapshot(destination.boundary.sustain, fallback: incomingAudio),
                        energy: mixEnergy)
                    let timbreFit = TrackIntelligenceAnalyzer.cosineSimilarity(
                        source.boundary.before.embedding, destination.boundary.after.embedding)
                    let lengthFit: Double = switch bars {
                    case 64: vocalConflict < 0.16 && structuralFit > 0.62 ? 1 : 0.34
                    case 32: 0.96
                    default: 0.62
                    }
                    let salience = min(max((source.boundary.salience + destination.boundary.salience) * 0.5, 0), 1)
                    let targetPenalty: Double
                    if bestChoice { targetPenalty = 0 }
                    else if let desiredCompletionTime {
                        targetPenalty = MixCadencePolicy.penalty(
                            deviation: (start + duration - desiredCompletionTime) / rate, beatSeconds: beat / rate)
                    } else {
                        targetPenalty = min(max(start - earliest, 0) / max(barDuration * 32, 1), 1) * 0.45 * 0.12
                    }
                    let suggestionPenalty = suggestedEntryDistancePenalty(entry: entry,
                        suggestion: suggestedEntryTime, barDuration: 240 / incomingBPM)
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
                    score += Self.anchoredCandidateBonus - handoffPenalty
                    score -= routineEdgePenalty(outgoingKind: source.boundary.after.kind,
                        incomingKind: destination.boundary.after.kind, start: start, entry: entry,
                        outgoing: outgoing, incoming: incoming)
                    score -= wholeOverlapPenalty(outgoing: outgoing, incoming: incoming, start: start, entry: entry,
                        bars: bars, handoff: handoff, incomingRate: incomingRate)

                    let vocalMode = vocalMixMode(for: vocals)
                    var primary = chooseStyle(outgoing: outgoing, incoming: incoming, candidateID: candidateID,
                        vocalMode: vocalMode, incomingKind: destination.boundary.after.kind,
                        outgoingKind: source.boundary.after.kind, bars: bars,
                        incomingEntryTime: entry, outgoingHandoffTime: handoffTime)
                    if primary == .dropSwitch, requestedTransitionStyle == nil, destination.boundary.after.kind != .drop {
                        primary = vocalMode == .instrumental ? .layeredBlend : .filterDissolve
                    }
                    var styles: Set<MagicMixStyle> = [primary]
                    if requestedTransitionStyle == nil {
                        // A swap is the gesture these moments are made for.
                        if !MagicMixAutomationMath.bassSwapIsCoolingDown(recentStyles: recentStyles) { styles.insert(.bassSwap) }
                        if vocalMode != .instrumental || mixEnergy == .cool { styles.insert(.filterDissolve) }
                        if bars >= 32, vocalConflict < 0.25 { styles.insert(.layeredBlend) }
                    }
                    let allowed = styles.filter { style in
                        permitsStyle(style) && (style == primary
                            || MeterMixPolicy.allowsAutoStyle(style, outgoing: outgoing.beatGridMap, incoming: incoming.beatGridMap))
                    }
                    for style in allowed.sorted(by: { $0.rawValue < $1.rawValue }) {
                        guard style != .echoCut || EchoCutEnvelope.supportsNormalApproach(bars: bars, handoff: handoff) else { continue }
                        let windows = overlapWindows(outgoing: outgoing, start: start, entry: entry, bars: bars, incomingRate: incomingRate)
                        if bassPatternGateRejects(outgoing: outgoing, incoming: incoming, bars: bars, style: style,
                                                  outgoingWindow: windows?.outgoing, incomingWindow: windows?.incoming) { continue }
                        let bassPenalty = bassPatternPenalty(outgoing: outgoing, incoming: incoming, bars: bars, style: style,
                                                             outgoingWindow: windows?.outgoing, incomingWindow: windows?.incoming)
                        let musicalAdjustment = outgoingKnowledge.flatMap { sourceTimeline in incomingKnowledge.map { destinationTimeline in
                            MusicalPlacementKnowledge.assess(outgoing: sourceTimeline, incoming: destinationTimeline,
                                outgoingGenre: outgoing.genre, incomingGenre: incoming.genre, start: start, entry: entry,
                                bars: bars, handoff: handoff, style: style, intent: mixEnergy).adjustment
                        } } ?? 0
                        let patientBonus = requestedTransitionStyle == nil && MixHandoffRules.layeredStyles.contains(style)
                            ? PatientBlendOpportunity.bonus(bars: bars, recent: recentBlendBars, vocalConflict: vocalConflict) : 0
                        placements.append(MusicalPlacement(
                            bars: bars, start: start, entry: entry, handoff: handoff,
                            outgoingKind: source.boundary.after.kind, incomingKind: destination.boundary.after.kind,
                            style: style, vocals: vocals, heatLift: heatLift,
                            score: score + musicalAdjustment + patientBonus - bassPenalty
                                + (strategy?.placementBonus(style: style, bars: bars, candidateType: type) ?? 0),
                            musicalAdjustment: musicalAdjustment,
                            candidateType: type))
                    }
                }
            }
        }
        return placements
    }
}
