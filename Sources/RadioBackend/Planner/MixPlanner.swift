// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Pure placement/descriptor score. All inputs are immutable values captured
/// before leaving the UI actor; no controller, library or audio nodes escape.
struct MixPlanner: Sendable {
    func outgoingCompletionLimit(_ deck: MixPlanningDeck) -> TimeInterval {
        min(placementWindow?.latestFinish ?? .infinity,
            max(0, deck.duration - TransitionHandoff.sourceEndMargin(rate: deck.waveformPlaybackRate)))
    }

    typealias DeckControls = TransitionEnvelope.DeckControls
    typealias TransitionPlan = TransitionEnvelope.TransitionPlan
    typealias TransitionPerformanceProfile = TransitionEnvelope.TransitionPerformanceProfile
    typealias VocalMixMode = TransitionEnvelope.VocalMixMode
    typealias StructuralBoundary = MixStructureBoundary
    var mixEnergy: MagicMixEnergy = .neutral
    var mixIntensity: MagicMixIntensity = .normal
    var requestedTransitionStyle: MagicMixStyle? = nil
    var requestedTransitionFamily: MixTransitionFamily? = nil
    var continuousMixEnabled = false
    var continuousDuration: Double = 240
    var bestChoice = false
    var conservativeChoice = false
    var activeEmergencyMode = false
    var soloProtection: (identity: String, start: Double)? = nil
    var completedMixCount = 0
    var previousStyle: MagicMixStyle? = nil
    var recentStyles: [MagicMixStyle] = []
    var recentBlendBars: [Int] = []
    var outgoingControls: DeckControls? = nil
    var incomingControls: DeckControls? = nil
    var continuousSafetyLoopDeckIndex: Int? = nil
    var searchPolicy = AutoMixSearchPolicy()
    var activeStyleAffinities: [String: Double] = [:]
    var sessionSeed: UInt64 = 0
    var performanceTouches: PerformanceTouches = .none
    /// A one-decision safety retry can cap the next search without changing
    /// the user's saved style preference. Nil keeps the full planner palette.
    var maximumTransitionBars: Int? = nil
    var requiredTransitionBars: Int? = nil
    var placementWindow: RadioMixPlacement.Window? = nil
    /// Behaviour behind Settings switches. The controller copies the user's
    /// choices here; tests and the default planner use the shipped defaults.
    var experimental: Set<ExperimentalFeature> = Set(ExperimentalFeature.allCases.filter { $0.defaultEnabled })
    // Only populated on the local screen() copy. Every candidate shares the
    // same immutable outgoing snapshot; no cache survives to a later decision.
    private(set) var screeningOutgoingBoundaries: [StructuralBoundary]? = nil
    private(set) var screeningOutgoingKnowledge: MusicalPlacementKnowledge.Timeline? = nil

    /// Exact styles are internal planner probes; the UI supplies a family.
    /// Neither automatic alternatives nor conservative fallbacks may escape it.
    func permitsStyle(_ style: MagicMixStyle) -> Bool {
        if let family = requestedTransitionFamily, !family.contains(style) { return false }
        if let requestedTransitionStyle { return style == requestedTransitionStyle }
        if let family = requestedTransitionFamily { return family.contains(style) }
        return style != .brake && style != .backspin
    }
    func incomingPostMixSourceRunway(incomingRate: Double, bars: Int = 0) -> TimeInterval {
        if bestChoice && !activeEmergencyMode {
            // Preserve a solo passage and another exit, not a hidden average
            // playtime. Long entrances need a little more breathing room.
            let minimum = conservativeChoice
                ? MixQualityPolicy.minimumSoloSeconds(average: continuousDuration) : 40
            return max(bars >= 64 ? 96 : 64, minimum) * max(incomingRate, 0.01)
        }
        let wallSeconds = max(
            MagicMixAutomationMath.incomingPostMixRunwaySeconds(
                continuous: continuousMixEnabled, averagePlaybackSeconds: continuousDuration),
            Self.longEntranceRunwaySeconds(bars: bars, continuous: continuousMixEnabled,
                                           averagePlaybackSeconds: continuousDuration))
        return wallSeconds * max(incomingRate.isFinite ? incomingRate : 1, 0.01)
    }

    /// A 64-bar entrance spends two minutes of the incoming record before it
    /// is ever the master. In the build-287 session that left Frequency with
    /// 115 s of a 280 s file, so its own exit had to be a 16-bar dissolve
    /// pressed against the end of the file. A long entrance is allowed only
    /// when three quarters of the cadence's playtime still remains after it.
    static func longEntranceRunwaySeconds(bars: Int, continuous: Bool, averagePlaybackSeconds: TimeInterval) -> TimeInterval {
        guard continuous, bars >= 64 else { return 0 }
        return MixQualityPolicy.trackSeconds(averagePlaybackSeconds) * 0.75
    }
    enum PlanningError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let value) = self { value } else { nil } }
    }
    struct MusicalPlacement: Sendable {
        let bars: Int
        let start: TimeInterval
        let entry: TimeInterval
        let handoff: Double
        let outgoingKind: PhraseKind
        let incomingKind: PhraseKind
        /// Choreography is auditioned together with the cue pair. Choosing it
        /// later can turn a good pair of phrases into a poor actual overlap.
        let style: MagicMixStyle
        let vocals: (outgoing: Double, incoming: Double, overlap: Double)
        /// Signed perceived-energy change: positive heats, negative cools.
        let heatLift: Double
        let score: Double
        /// Arrangement evidence orders already-safe placements. It must not
        /// turn a ranking preference into an admission gate (or let a bonus
        /// authorize a descriptor that failed on its own).
        var musicalAdjustment = 0.0
        var admissionScore: Double? = nil
        var candidateType: MixCandidateType = .structural
    }

    /// Entry times that place a drop (or, for records without one, a chorus)
    /// exactly on the bass handoff of a mix `sourceSpan` seconds long in the
    /// incoming record's own time.
    static func handoffAlignedEntries(sections: [PhraseSection], sourceSpan: TimeInterval,
                                      handoff: Double, maximum: TimeInterval) -> [TimeInterval] {
        let drops = sections.filter { $0.kind == .drop }
        let energetic = drops.isEmpty ? sections.filter { $0.kind == .chorus } : drops
        return energetic.map { $0.start - sourceSpan * handoff }.filter { $0 >= 0 && $0 <= maximum }
    }

    func makeTransitionPlan(
        outgoing: MixPlanningDeck, incoming: MixPlanningDeck, candidateID: String,
        suggestedEntryTime: TimeInterval?, desiredHandoffTime: TimeInterval?,
        allowConservativeFallback: Bool = false
    ) throws -> TransitionPlan {
        let plan: TransitionPlan
        do {
            plan = try makeUnnormalizedTransitionPlan(outgoing: outgoing, incoming: incoming,
                candidateID: candidateID, suggestedEntryTime: suggestedEntryTime,
                desiredHandoffTime: bestChoice ? nil : desiredHandoffTime, allowConservativeFallback: allowConservativeFallback)
        } catch let error as PlanningError {
            guard let family = requestedTransitionFamily else { throw error }
            throw PlanningError.message("No safe \(family.label) transition: \(error.localizedDescription)")
        }
        guard plan.isEmergency || permitsStyle(plan.style) else {
            let label = requestedTransitionFamily?.label ?? requestedTransitionStyle?.label ?? "Auto"
            throw PlanningError.message("No safe \(label) transition was found for this pair; choose Auto or a different family")
        }
        // Every plan, whichever search produced it, passes the same final
        // rules. The searches apply them per candidate; this is the one place
        // a plan cannot slip past them.
        if let rule = finalEligibility(plan: plan, outgoing: outgoing, incoming: incoming) {
            throw PlanningError.message("No eligible transition: \(rule)")
        }
        let result = normalized(plan, outgoing: outgoing, incoming: incoming)
        if let reason = MixMusicalSafety.rejection(plan: result, outgoing: outgoing, incoming: incoming,
            source: outgoingControls ?? outgoing.controls, intensity: mixIntensity) {
            throw PlanningError.message("No safe musical overlap: \(reason)")
        }
        return result
    }

    /// The fallback shortens a plan that fails `finalEligibility` at the same
    /// handoff: 64 → 32 → 16 bars, then gives up.
    static func shorterFallbackBars(after bars: Int) -> Int? {
        switch bars {
        case 33...: 32
        case 17...32: 16
        default: nil
        }
    }

    private func normalized(_ plan: TransitionPlan, outgoing: MixPlanningDeck, incoming: MixPlanningDeck) -> TransitionPlan {
        var performed = EchoCutEnvelope.compact(plan, outgoingBPM: outgoing.bpm ?? 120, incomingBPM: incoming.bpm ?? 120)
        performed.placementScore = plan.placementScore
        guard let cool = coolAssessment(plan: performed, outgoing: outgoing, incoming: incoming) else {
            return annotated(arranged(performed, outgoing: outgoing, incoming: incoming), outgoing: outgoing, incoming: incoming)
        }
        let cooled = TransitionPlan(bars: performed.bars, style: performed.style, startTime: performed.startTime,
            incomingEntryTime: performed.incomingEntryTime, bassHandoff: performed.bassHandoff,
            vocalMode: performed.vocalMode, tempoTargetPercent: performed.tempoTargetPercent,
            heatLift: cool.energyDelta, performance: performed.performance,
            outgoingBoundaryKind: performed.outgoingBoundaryKind, incomingBoundaryKind: performed.incomingBoundaryKind,
            isEmergency: performed.isEmergency, isSelectedEchoExit: performed.isSelectedEchoExit,
            placementScore: performed.placementScore)
        return annotated(arranged(cooled, outgoing: outgoing, incoming: incoming), outgoing: outgoing, incoming: incoming)
    }

    /// Compute diagnostics only for the returned plan, not per descriptor
    /// sample. Compaction has already resolved the actual source cut point.
    private func annotated(_ plan: TransitionPlan, outgoing: MixPlanningDeck, incoming: MixPlanningDeck) -> TransitionPlan {
        guard !plan.isEmergency,
              let source = screeningOutgoingKnowledge ?? MusicalPlacementKnowledge.Timeline(outgoing),
              let destination = MusicalPlacementKnowledge.Timeline(incoming) else { return plan }
        var result = plan
        result.musicalPlacement = MusicalPlacementKnowledge.assess(outgoing: source, incoming: destination,
            outgoingGenre: outgoing.genre, incomingGenre: incoming.genre, start: plan.startTime, entry: plan.incomingEntryTime,
            bars: plan.bars, handoff: plan.bassHandoff, style: plan.style, intent: mixEnergy)
        return result
    }

    func arranged(_ plan: TransitionPlan, outgoing: MixPlanningDeck, incoming: MixPlanningDeck) -> TransitionPlan {
        var result = plan
        result.musicalSafety = plan.isEmergency ? .emergency : conservativeChoice ? .conservative : .standard
        result.percussionBridge = experimental.contains(.percussionBridges) && !plan.isEmergency && plan.bars >= 16
            && [.invisibleBlend, .layeredBlend, .technoLayer, .mosaic, .bassSwap, .filterDissolve].contains(plan.style)
            && (MixMusicalSafety.conflictingBass(outgoing, incoming) || MixMusicalSafety.incompatible(outgoing, incoming)
                || (conservativeChoice && (MixMusicalSafety.keyUnknown(outgoing) || MixMusicalSafety.keyUnknown(incoming))))
        result.vocalArrangement = VocalMixArrangement.make(plan: plan, outgoing: outgoing.audioIntelligence,
            incoming: incoming.audioIntelligence, bpm: outgoing.bpm ?? 120, incomingBPM: incoming.bpm ?? 120)
        result.accent = TransitionAccent.choose(plan: result, mode: performanceTouches, outgoing: outgoing,
            incoming: incoming, seed: sessionSeed, sequence: completedMixCount, energy: mixEnergy)
        return result
    }

    func coolAssessment(plan: TransitionPlan, outgoing: MixPlanningDeck, incoming: MixPlanningDeck) -> CoolMixPolicy.Assessment? {
        guard mixEnergy == .cool, let sourceBPM = outgoing.bpm, let incomingBPM = incoming.bpm else { return nil }
        return CoolMixPolicy.assess(
            outgoing: CoolMixPolicy.Timeline(audio: outgoing.audioIntelligence, bpm: sourceBPM),
            at: plan.startTime + Double(plan.bars * 4) * 60 / sourceBPM * plan.bassHandoff,
            incoming: CoolMixPolicy.Timeline(audio: incoming.audioIntelligence, bpm: incomingBPM),
            at: plan.incomingEntryTime + Double(plan.bars * 4) * 60 / incomingBPM * plan.bassHandoff)
    }

    private func plan(for placement: MusicalPlacement, outgoing: MixPlanningDeck, incoming: MixPlanningDeck) throws -> TransitionPlan {
        let bpm = outgoing.bpm ?? 120
        let beat = 60 / bpm
        let incomingRate = bpm / max(incoming.bpm ?? bpm, 1)
        let vocalMode = vocalMixMode(for: placement.vocals)
        var style = placement.style
        // An actual incoming drop earns a drop switch; a label elsewhere
        // in the track does not. This avoids forcing theatrical switches
        // onto ordinary verse/outro pairings.
        if style == .dropSwitch, placement.incomingKind != .drop {
            if requestedTransitionStyle == .dropSwitch {
                throw PlanningError.message(
                    "Drop Switch requires an analyzed drop boundary in both tracks"
                )
            }
            style = vocalMode == .instrumental ? .layeredBlend : .filterDissolve
        }

        let startingTempo = outgoing.effectiveBPM ?? bpm
        let destinationTempo = incoming.bpm ?? startingTempo
        let tempoTargetPercent = MagicMixAutomationMath.soloTempoTargetPercent(
            startingBPM: startingTempo, destinationBPM: destinationTempo, energy: mixEnergy)
        let duration = Double(placement.bars * 4) * beat
        let performance = transitionPerformanceProfile(
            outgoing: outgoing,
            incoming: incoming,
            outgoingStart: placement.start,
            incomingEntry: placement.entry,
            duration: duration,
            incomingRate: incomingRate,
            handoff: placement.handoff,
            bars: placement.bars,
            style: style,
            incomingBoundaryKind: placement.incomingKind
        )
        return TransitionPlan(
            bars: placement.bars,
            style: style,
            startTime: placement.start,
            incomingEntryTime: placement.entry,
            bassHandoff: placement.handoff,
            vocalMode: vocalMode,
            tempoTargetPercent: tempoTargetPercent,
            heatLift: placement.heatLift,
            performance: performance,
            outgoingBoundaryKind: placement.outgoingKind,
            incomingBoundaryKind: placement.incomingKind,
            placementScore: placement.score
        )
    }

    private func makeUnnormalizedTransitionPlan(
        outgoing: MixPlanningDeck,
        incoming: MixPlanningDeck,
        candidateID: String,
        suggestedEntryTime: TimeInterval?,
        desiredHandoffTime: TimeInterval?,
        allowConservativeFallback: Bool = false
    ) throws -> TransitionPlan {
        try Task.checkCancellation()
        guard outgoing.duration.isFinite, outgoing.duration > 0, outgoing.duration <= 7_200,
              incoming.duration.isFinite, incoming.duration > 0, incoming.duration <= 7_200,
              outgoing.currentTime.isFinite, outgoing.currentTime >= 0,
              outgoing.downbeatOffset.isFinite, incoming.downbeatOffset.isFinite,
              incoming.bpm.map({ $0.isFinite && $0 > 0 }) ?? true,
              outgoing.bpm.map({ $0.isFinite && $0 > 0 }) ?? false else {
            throw PlanningError.message("Track timing is invalid; refresh its analysis before planning")
        }
        // Phrase sections, downbeatOffset, and currentTime all live in source-file
        // time. The analyzed BPM is therefore the correct grid here; effective
        // BPM is a wall-clock tempo and would shorten/lengthen the bar count
        // whenever the tempo fader is not at zero.
        guard let bpm = outgoing.bpm, bpm > 0 else {
            throw PlanningError.message("The outgoing tempo is unavailable")
        }
        let beat = 60 / bpm
        let barDuration = beat * 4
        let incomingRate = bpm / max(incoming.bpm ?? bpm, 1)
        let exitEvaluation = incomingExitEvaluation(outgoing: outgoing, incoming: incoming)
        let latestCompletion = cadenceDeadline(outgoing: outgoing, desiredCompletion: desiredHandoffTime)
        // A uniform passage may have no labelled boundary near the requested
        // cadence. Auto can still try a conservative bar-aligned overlap;
        // musical analysis and PCM audition still run before it is committed.
        let useConservativeFallback = allowConservativeFallback
            || ((bestChoice || desiredHandoffTime != nil) && requestedTransitionStyle == nil)

        // Prefer the holistic planner whenever the current fine-grained timelines
        // are available. It searches outgoing and incoming boundaries as a
        // pair and chooses an established or event-led length. The older
        // phrase-only path below remains a safe fallback while a legacy cache
        // entry is being refreshed.
        let structuralPlacement = pairedMusicalPlacement(
            outgoing: outgoing,
            incoming: incoming,
            candidateID: candidateID,
            suggestedEntryTime: suggestedEntryTime,
            desiredCompletionTime: desiredHandoffTime,
            exitEvaluation: exitEvaluation
        )
        let mayUseGridLedTechnoPlacement = permitsStyle(.technoLayer) && (requestedTransitionStyle == .technoLayer
            || autoTechnoLayerSuitability(
                outgoing: outgoing,
                incoming: incoming,
                candidateID: candidateID,
                bars: 32
            ) != nil)
        let gridPlacement = mayUseGridLedTechnoPlacement
            ? technoGridPlacement(
                outgoing: outgoing,
                incoming: incoming,
                suggestedEntryTime: suggestedEntryTime,
                desiredCompletionTime: desiredHandoffTime,
                exitEvaluation: exitEvaluation
            )
            : nil
        let finalists = [structuralPlacement, gridPlacement].compactMap { $0 }
        let earliestFinalist = finalists.map(\.start).min() ?? outgoing.currentTime
        func finalistRank(_ placement: MusicalPlacement) -> Double {
            placement.score - (bestChoice ? BestMixOpportunity.waitingCost(start: placement.start,
                earliest: earliestFinalist, rate: outgoing.waveformPlaybackRate, bpm: bpm, conservative: conservativeChoice) : 0)
        }
        let placement = finalists.max { finalistRank($0) < finalistRank($1) }
        if let placement {
            return try plan(for: placement, outgoing: outgoing, incoming: incoming)
        }

        let mayUseContinuousLoopFallback = continuousSafetyLoopDeckIndex == outgoing.index
            && outgoing.isLooping
        if outgoing.audioIntelligence?.isCurrent == true,
           incoming.audioIntelligence?.isCurrent == true,
           !mayUseContinuousLoopFallback,
            !useConservativeFallback {
            if requestedTransitionStyle == .technoLayer {
                throw PlanningError.message(
                    "Techno Layer requires at least 32 aligned bars with a stable, vocal-safe overlap"
                )
            }
            if requestedTransitionStyle == .dropSwitch {
                throw PlanningError.message(
                    "No safe drop-to-drop placement was found between \(outgoing.title) and \(incoming.title)"
                )
            }
            throw PlanningError.message(
                "No musically convincing phrase pair was found between \(outgoing.title) and \(incoming.title)"
            )
        }

        var earliest = earliestMusicalStart(outgoing, beat: beat)
        let incomingCueHints = cueHints(for: incoming)
        let coolOutgoing = mixEnergy == .cool ? CoolMixPolicy.Timeline(audio: outgoing.audioIntelligence, bpm: outgoing.bpm) : nil
        let coolIncoming = mixEnergy == .cool ? CoolMixPolicy.Timeline(audio: incoming.audioIntelligence, bpm: incoming.bpm) : nil
        let coolPockets = coolIncoming?.pocketTimes() ?? []
        var entryCache: [Int: [TimeInterval]] = [:]
        func fallbackEntries(bars: Int) -> [TimeInterval] {
            if let cached = entryCache[bars] { return cached }
            let sourceSpan = Double(bars * 4) * beat * incomingRate
            let maximum = incoming.duration - sourceSpan - incomingPostMixSourceRunway(incomingRate: incomingRate, bars: bars)
            guard maximum >= 0 else { entryCache[bars] = []; return [] }
            var times = incoming.audioIntelligence?.phrases.filter {
                $0.start <= min(max(incoming.duration * searchPolicy.entrySearchFraction, 32), maximum)
            }.map(\.start) ?? []
            times += MixCueHints.entryTimes(hints: incomingCueHints, sourceDuration: sourceSpan,
                handoff: TransitionHandoff.structuralFraction, maximum: maximum)
            times += coolPockets.map { $0 - sourceSpan * TransitionHandoff.structuralFraction }
            // Land the incoming record's first full-energy section on the bass
            // handoff. Starting the record at bar one and hoping its build
            // arrives in time handed the room an intro exactly when the old
            // record's low end was being taken away.
            // The fallback re-scores entries at the chosen style's own handoff
            // fraction, so offer an aligned entry for every fraction it can use.
            var alignedEnergetic: [TimeInterval] = []
            for fraction in [TransitionHandoff.structuralFraction, 0.625, 0.5] {
                alignedEnergetic += Self.handoffAlignedEntries(
                    sections: incoming.phraseSections, sourceSpan: sourceSpan,
                    handoff: fraction, maximum: maximum)
            }
            times += alignedEnergetic
            if let window = placementWindow, window.earliestEntry > 0 {
                times.append(alignedBarTime(window.earliestEntry, deck: incoming, rule: .up))
            }
            if let suggestedEntryTime, suggestedEntryTime <= maximum { times.append(suggestedEntryTime) }
            if alignedEnergetic.isEmpty, incoming.downbeatOffset <= maximum { times.append(incoming.downbeatOffset) }
            times = Array(Set(times.map {
                alignedBarTime($0, deck: incoming, rule: .toNearestOrAwayFromZero)
            }.filter { time in
                time >= 0 && time <= maximum
                    && placementWindow?.accepts(entry: time, span: sourceSpan) != false
                    && (exitEvaluation == nil || exitEvaluation?.assess(entry: time, bars: bars) != nil)
            })).sorted()
            entryCache[bars] = times
            return times
        }
        let desiredBars: [Int] = if requestedTransitionStyle == .technoLayer
            || requestedTransitionStyle == .invisibleBlend
            || requestedTransitionStyle == .mosaic {
            [64, 32]
        } else {
            switch mixEnergy {
            case .heat, .doubleHeat: [32, 64, 16]
            case .neutral: [32, 64, 16]
            case .cool: [64, 32, 16]
            }
        }
        guard let bars = AutoMixSearchPolicy.fallbackBars(
            choices: desiredBars.filter { bars in
                permitsMixLength(bars, outgoing: outgoing)
                    && (requestedTransitionStyle != .echoCut || EchoCutEnvelope.supportsNormalApproach(
                        bars: bars, handoff: TransitionHandoff.fallbackFraction(style: .echoCut, bars: bars, energy: mixEnergy)))
                    && latestCompletion.map { earliest + Double(bars * 4) * beat <= $0 } != false
                    // The long-entrance runway grows with the candidate length;
                    // the shared policy below only sees the shortest runway.
                    && max(incoming.downbeatOffset, 0) + Double(bars * 4) * beat * incomingRate
                        + incomingPostMixSourceRunway(incomingRate: incomingRate, bars: bars) <= incoming.duration
                    && !fallbackEntries(bars: bars).isEmpty
            }, earliest: alignedBarTime(earliest, deck: outgoing, rule: .up),
            outgoingDuration: outgoingCompletionLimit(outgoing), incomingDuration: incoming.duration,
            incomingDownbeat: incoming.downbeatOffset, beat: beat, incomingRate: incomingRate,
            postMixRunway: incomingPostMixSourceRunway(incomingRate: incomingRate),
            latestCompletion: latestCompletion
        ) else {
            throw PlanningError.message("The selected tracks do not have 16 aligned bars available for a safe mix")
        }
        let duration = Double(bars * 4) * beat
        if let desiredHandoffTime {
            earliest = max(earliest, MagicMixAutomationMath.continuousEarliestCompletion(
                target: desiredHandoffTime, bpm: bpm, sourceRate: outgoing.waveformPlaybackRate,
                average: continuousDuration) - duration)
        }
        let latestStartForTrack = min(outgoingCompletionLimit(outgoing), latestCompletion ?? outgoing.duration) - duration
        let earliestAligned = alignedBarTime(earliest, deck: outgoing, rule: .up)
        let latestAligned = alignedBarTime(latestStartForTrack, deck: outgoing, rule: .down)
        guard earliestAligned <= latestAligned else {
            throw PlanningError.message("The outgoing track has no complete aligned phrase remaining")
        }
        let targetStart = desiredHandoffTime.map { max($0 - duration, earliest) }
        let latestUsefulStart = targetStart == nil && !bestChoice
            ? min(latestStartForTrack, outgoing.currentTime + beat * 128) : latestStartForTrack
        let preferences = outgoingPhrasePreferences(candidateID: candidateID)
        let candidates = outgoing.phraseSections.filter {
            $0.start >= earliest && $0.start <= latestUsefulStart && $0.start + duration <= outgoingCompletionLimit(outgoing)
        }
        let phraseStart = candidates.min { left, right in
            let leftRank = preferences.firstIndex(of: left.kind) ?? preferences.count
            let rightRank = preferences.firstIndex(of: right.kind) ?? preferences.count
            let leftVocal = vocalScore(outgoing.audioIntelligence, at: left.start)
            let rightVocal = vocalScore(outgoing.audioIntelligence, at: right.start)
            let leftTiming = fallbackTimingCost(start: left.start, target: targetStart, earliest: earliest, outgoing: outgoing)
            let rightTiming = fallbackTimingCost(start: right.start, target: targetStart, earliest: earliest, outgoing: outgoing)
            let leftScore = MixPlacementScorer.sourceCost(evidence: .phraseStart,
                timing: leftTiming, rank: leftRank, beat: beat, vocal: leftVocal)
            let rightScore = MixPlacementScorer.sourceCost(evidence: .phraseStart,
                timing: rightTiming, rank: rightRank, beat: beat, vocal: rightVocal)
            return leftScore < rightScore
        }.map { alignedBarTime($0.start, deck: outgoing, rule: .toNearestOrAwayFromZero) }
            .flatMap { (earliestAligned...latestAligned).contains($0) ? $0 : nil }
        let gridStart: TimeInterval = {
            let desired = targetStart ?? earliest
            let phraseDuration = barDuration * 8
            let phraseIndex = ((desired - outgoing.downbeatOffset) / phraseDuration).rounded(
                targetStart == nil ? .up : .toNearestOrAwayFromZero
            )
            let aligned = outgoing.downbeatOffset + phraseIndex * phraseDuration
            // Clamp to bar-aligned bounds, never to an arbitrary end-of-file
            // timestamp. Starting even a few milliseconds off the grid makes
            // an otherwise tempo-correct transition sound soft and doubled.
            var start = min(max(aligned, earliestAligned), latestAligned)
            // The grid must not land the handoff in the approach to, or the
            // body of, an outgoing drop. Step a phrase at a time past it.
            var steps = 0
            while handoffViolatesOutgoingDrop(outgoing: outgoing, handoffTime: start + duration * TransitionHandoff.structuralFraction),
                  start + phraseDuration <= latestAligned, steps < 16 {
                start += phraseDuration; steps += 1
            }
            return start
        }()
        let start = phraseStart ?? gridStart
        let entryTimes = fallbackEntries(bars: bars)
        guard !entryTimes.isEmpty else {
            throw PlanningError.message("The recommended track has no safe phrase long enough for this mix")
        }

        let incomingPreferences = incomingPhrasePreferences(candidateID: candidateID)
        typealias AssessedEntry = (time: TimeInterval, kind: PhraseKind?, score: Double,
                                  heatLift: Double, vocals: (outgoing: Double, incoming: Double, overlap: Double))
        func assessEntryTimes(
            outgoingStart: TimeInterval,
            handoffFraction: Double,
            bars: Int,
            entryTimes: [TimeInterval]
        ) -> [AssessedEntry] {
            let duration = Double(bars * 4) * beat
            let outgoingHandoffTime = outgoingStart + duration * handoffFraction
            let outgoingHandoffPhrase = phraseProfile(
                outgoing.audioIntelligence,
                at: max(outgoingHandoffTime - beat * 0.5, outgoingStart)
            )
            let outgoingEnergy = outgoingHandoffPhrase?.energy
                ?? outgoing.audioIntelligence?.energy ?? 0.5
            let outgoingDensity = outgoingHandoffPhrase?.rhythmicDensity
                ?? outgoing.audioIntelligence?.rhythmicDensity ?? 0.5
            let outgoingBass = outgoingHandoffPhrase?.bassWeight
                ?? outgoing.audioIntelligence?.bassWeight ?? 0.33
            let incomingPhraseSpan = duration / Double(max(bars, 1)) * 8 * incomingRate
            return entryTimes.map { (entry: TimeInterval) -> AssessedEntry in
                let vocals = vocalProfile(
                    outgoing: outgoing.audioIntelligence,
                    outgoingStart: outgoingStart,
                    incoming: incoming.audioIntelligence,
                    incomingStart: entry,
                    duration: duration,
                    incomingRate: incomingRate
                )
                // Entry phrases determine what can be layered, but the phrase
                // under the bass/leadership handoff determines whether the
                // transition keeps its energy. These can be tens of bars apart.
                let incomingHandoffTime = entry + duration * handoffFraction * incomingRate
                let phrase = phraseProfile(incoming.audioIntelligence, at: incomingHandoffTime)
                let followingPhrase = phraseProfile(
                    incoming.audioIntelligence,
                    at: min(incomingHandoffTime + incomingPhraseSpan + beat * incomingRate * 0.5, incoming.duration)
                )
                let rank = (phrase?.kind).flatMap { incomingPreferences.firstIndex(of: $0) }
                    ?? incomingPreferences.count
                let kindFit = 1 - min(Double(rank) / Double(max(incomingPreferences.count, 1)), 1)
                let entryEnergy = phrase?.energy ?? incoming.audioIntelligence?.energy ?? 0.5
                let followingEnergy = followingPhrase?.energy ?? entryEnergy
                let sustainedEnergy = min(entryEnergy, followingEnergy)
                let outgoingHeat = heatSnapshot(outgoingHandoffPhrase, fallback: outgoing.audioIntelligence)
                let incomingHeat = heatSnapshot(phrase, fallback: incoming.audioIntelligence)
                let followingHeat = heatSnapshot(followingPhrase, fallback: incoming.audioIntelligence)
                let cool = CoolMixPolicy.assess(outgoing: coolOutgoing, at: outgoingHandoffTime,
                    incoming: coolIncoming, at: incomingHandoffTime)
                let heatLift = cool?.energyDelta ?? sustainedEnergyDelta(
                    outgoing: outgoingHeat,
                    incoming: incomingHeat,
                    following: followingHeat
                )
                let energyFit = MixPlacementScorer.directionFit(evidence: .entry, intent: mixEnergy,
                    heatLift: heatLift, neutralDifference: sustainedEnergy - outgoingEnergy, coolFit: cool?.directionFit)
                let incomingDensity = phrase?.rhythmicDensity
                    ?? incoming.audioIntelligence?.rhythmicDensity ?? 0.5
                let incomingBass = phrase?.bassWeight
                    ?? incoming.audioIntelligence?.bassWeight ?? 0.33
                let densityFit = exp(-abs(incomingDensity - outgoingDensity) / 0.30)
                let bassContinuity = exp(-abs(incomingBass - outgoingBass) / 0.28)
                let momentumFit: Double = switch mixEnergy {
                case .heat, .doubleHeat: min(max((followingEnergy - entryEnergy + 0.08) / 0.24, 0), 1)
                case .neutral: exp(-abs(followingEnergy - entryEnergy) / 0.24)
                case .cool: cool?.narrativeFit ?? exp(-abs(followingEnergy - entryEnergy) / 0.24)
                }
                // Reject a superficially good handoff that immediately falls
                // into a weak next phrase. Looking one full phrase ahead makes
                // the plan behave like a DJ reading the record, not a matcher
                // comparing two isolated snapshots.
                let energyCliff = max(outgoingEnergy - min(entryEnergy, followingEnergy) - 0.08, 0)
                let earlyFit = 1 - min(entry / max(incoming.duration * 0.45, 1), 1)
                let heatShortfall = max(MagicMixAutomationMath.minimumAudibleHeatLift(
                    from: MagicMixAutomationMath.heatIntensity(outgoingHeat)) - heatLift, 0)
                let structuralLift = phrase?.kind == .drop ? 0.09
                    : (phrase?.kind == .build && followingPhrase?.kind == .drop ? 0.07 : 0)
                let score = MixPlacementScorer.score(.init(
                    vocalSafety: 1 - vocals.overlap, structuralFit: kindFit, directionFit: energyFit,
                    densityFit: densityFit, bassContinuity: bassContinuity, narrativeFit: momentumFit,
                    earlyFit: earlyFit, energyCliff: energyCliff, directionShortfall: heatShortfall,
                    structuralLift: structuralLift, coolAdjustment: cool?.scoreAdjustment ?? 0),
                    evidence: .entry, intent: mixEnergy)
                let cueBonus = max(
                    MixCueHints.bonus(at: entry, hints: incomingCueHints, beat: beat * incomingRate, incoming: true),
                    MixCueHints.bonus(at: incomingHandoffTime, hints: incomingCueHints, beat: beat * incomingRate, incoming: true)
                )
                return (entry, phrase?.kind, score + cueBonus
                    + MixQualityPolicy.doubleHeatPlacementBonus(delta: heatLift, intent: mixEnergy), heatLift, vocals)
            }
        }
        // Once the style fixes the exit, rank only entries that can actually
        // pass the phrase gate. Shortening the overlap can change that set.
        func alignedEntry(start: TimeInterval, handoff: Double, bars: Int) -> AssessedEntry? {
            let choices = fallbackEntries(bars: bars).filter {
                MixHandoffRules.phraseAlignmentRejection(
                    outgoingGrid: outgoing.beatGridMap, outgoingTime: start,
                    incomingGrid: incoming.beatGridMap, incomingTime: $0) == nil
            }
            return assessEntryTimes(outgoingStart: start, handoffFraction: handoff, bars: bars,
                                    entryTimes: choices).max(by: { $0.score < $1.score })
        }
        let assessed = assessEntryTimes(outgoingStart: start, handoffFraction: TransitionHandoff.structuralFraction,
                                        bars: bars, entryTimes: entryTimes)
        guard var entry = assessed.max(by: { $0.score < $1.score }) else {
            throw PlanningError.message("No content-safe entry phrase was found")
        }
        var vocalMode = vocalMixMode(for: entry.vocals)
        // With no viable paired placement, choose a choreography for the
        // best fallback entry and reassess it at that style's aligned handoff.
        var style = chooseStyle(
                outgoing: outgoing,
                incoming: incoming,
                candidateID: candidateID,
                vocalMode: vocalMode,
                incomingKind: entry.kind,
                bars: bars,
                incomingEntryTime: entry.time,
                outgoingHandoffTime: start + duration * TransitionHandoff.structuralFraction
            )
        var bassHandoff = TransitionHandoff.fallbackFraction(style: style, bars: bars, energy: mixEnergy)

        let startingTempo = outgoing.effectiveBPM ?? bpm
        let destinationTempo = incoming.bpm ?? startingTempo
        let tempoTargetPercent = MagicMixAutomationMath.soloTempoTargetPercent(
            startingBPM: startingTempo, destinationBPM: destinationTempo, energy: mixEnergy)

        var finalStart = start
        if style == .dropSwitch,
           let dropPlacement = dropAlignedPlacement(
                outgoing: outgoing,
                incoming: incoming,
                duration: duration,
                incomingRate: incomingRate,
                handoff: bassHandoff,
                earliest: earliest,
                latest: latestUsefulStart,
                targetStart: targetStart
           ) {
            finalStart = dropPlacement.start
            entry = (
                dropPlacement.entry,
                PhraseKind.drop,
                entry.score,
                dropPlacement.heatLift,
                vocalProfile(
                    outgoing: outgoing.audioIntelligence,
                    outgoingStart: dropPlacement.start,
                    incoming: incoming.audioIntelligence,
                    incomingStart: dropPlacement.entry,
                    duration: duration,
                    incomingRate: incomingRate
                )
            )
            vocalMode = vocalMixMode(for: entry.vocals)
        } else if style == .dropSwitch {
            if requestedTransitionStyle == .dropSwitch {
                throw PlanningError.message(
                    "Drop Switch requires analyzed drops with enough aligned mix space in both tracks"
                )
            }
            style = vocalMode == .protectOutgoing ? .echoOut : .layeredBlend
            bassHandoff = phraseAlignedHandoff(proposed: 0.625, bars: bars)
        }
        if style != .dropSwitch {
            let musicalStart = musicalTransitionStart(
                outgoing: outgoing,
                duration: duration,
                handoff: bassHandoff,
                earliest: earliestAligned,
                latest: min(latestAligned, alignedBarTime(latestUsefulStart, deck: outgoing, rule: .down)),
                targetStart: targetStart
            )
            // Even when analysis cannot find a labelled structural section,
            // fall back to the eight-bar musical grid rather than an arbitrary
            // analyzer segment boundary in the middle of a verse.
            finalStart = musicalStart ?? gridStart
            // Re-score the incoming section against the outgoing structural
            // section we will actually use. The earlier provisional choice is
            // only for style selection and may no longer be musically suitable.
            if let reassessed = alignedEntry(start: finalStart, handoff: bassHandoff, bars: bars) {
                entry = reassessed
            }
            vocalMode = vocalMixMode(for: entry.vocals)
        }
        // fallbackEntries already enforces the exact source-time tail bound.
        let finalEntry = entry.time
        guard finalStart + duration <= outgoingCompletionLimit(outgoing) + 0.001,
              latestCompletion.map({ finalStart + duration <= $0 + 0.001 }) != false else {
            throw PlanningError.message("No complete transition fits the requested playback window")
        }
        guard !handoffViolatesOutgoingDrop(outgoing: outgoing, handoffTime: finalStart + duration * bassHandoff) else {
            throw PlanningError.message("The only remaining handoff would retire \(outgoing.title) inside or just before its drop")
        }
        // The near-target fallback must retain the structural planner's
        // high-confidence drift rejection, not trade beat safety for timing.
        if let fit = transitionGridFit(outgoing: outgoing, outgoingStart: finalStart,
                                       incoming: incoming, incomingStart: finalEntry, bars: bars),
           MixAcceptancePolicy.rejectsGrid(fit) {
            throw PlanningError.message("The near-term overlap has excessive predicted beat-grid drift")
        }
        func fallbackPlan(bars: Int, start: TimeInterval, handoff: Double, entry: AssessedEntry) -> TransitionPlan {
            let duration = Double(bars * 4) * beat
            let performance = transitionPerformanceProfile(
                outgoing: outgoing,
                incoming: incoming,
                outgoingStart: start,
                incomingEntry: entry.time,
                duration: duration,
                incomingRate: incomingRate,
                handoff: handoff,
                bars: bars,
                style: style,
                incomingBoundaryKind: entry.kind
            )
            return TransitionPlan(
                bars: bars,
                style: style,
                startTime: start,
                incomingEntryTime: entry.time,
                bassHandoff: handoff,
                vocalMode: vocalMixMode(for: entry.vocals),
                tempoTargetPercent: tempoTargetPercent,
                heatLift: entry.heatLift,
                performance: performance,
                outgoingBoundaryKind: nil,
                incomingBoundaryKind: entry.kind
            )
        }
        var candidate = fallbackPlan(bars: bars, start: finalStart, handoff: bassHandoff, entry: entry)
        // The fallback gates the style, not the length. A plan that fails the
        // final rules is shortened at the same handoff (64 → 32 → 16 bars)
        // before the planner gives up and names the rule.
        while let rule = finalEligibility(plan: candidate, outgoing: outgoing, incoming: incoming) {
            let candidateDuration = Double(candidate.bars * 4) * beat
            let handoffTime = candidate.startTime + candidateDuration * candidate.bassHandoff
            guard let shorter = Self.shorterFallbackBars(after: candidate.bars),
                  permitsMixLength(shorter, outgoing: outgoing) else {
                throw PlanningError.message("No eligible fallback transition: \(rule)")
            }
            let shorterHandoff = TransitionHandoff.fallbackFraction(style: style, bars: shorter, energy: mixEnergy)
            let shorterDuration = Double(shorter * 4) * beat
            let shorterStart = alignedBarTime(handoffTime - shorterDuration * shorterHandoff,
                deck: outgoing, rule: .toNearestOrAwayFromZero)
            guard shorterStart >= earliestAligned - 0.001,
                  shorterStart + shorterDuration <= outgoingCompletionLimit(outgoing) + 0.001,
                  latestCompletion.map({ shorterStart + shorterDuration <= $0 + 0.001 }) != false,
                  abs(shorterStart + shorterDuration * shorterHandoff - handoffTime) <= beat * 0.55,
                  let shorterEntry = alignedEntry(start: shorterStart, handoff: shorterHandoff, bars: shorter) else {
                throw PlanningError.message("No eligible fallback transition: \(rule)")
            }
            if let fit = transitionGridFit(outgoing: outgoing, outgoingStart: shorterStart,
                                           incoming: incoming, incomingStart: shorterEntry.time, bars: shorter),
               MixAcceptancePolicy.rejectsGrid(fit) {
                throw PlanningError.message("No eligible fallback transition: \(rule)")
            }
            candidate = fallbackPlan(bars: shorter, start: shorterStart, handoff: shorterHandoff, entry: shorterEntry)
        }
        return candidate
    }

    func cadenceDeadline(outgoing: MixPlanningDeck, desiredCompletion: TimeInterval?) -> TimeInterval? {
        guard !bestChoice, let desiredCompletion, desiredCompletion.isFinite, let bpm = outgoing.bpm, bpm > 0 else { return nil }
        let patient = requestedTransitionStyle == .technoLayer || requestedTransitionStyle == .invisibleBlend
            || requestedTransitionStyle == .mosaic
        return MagicMixAutomationMath.continuousLatestCompletion(
            target: desiredCompletion, current: outgoing.currentTime, bpm: bpm,
            sourceRate: outgoing.waveformPlaybackRate, minimumBars: patient ? 32 : 16, average: continuousDuration
        )
    }

    func earliestMusicalStart(_ outgoing: MixPlanningDeck, beat: Double) -> Double {
        let earliest = max(outgoing.currentTime + beat * 2, placementWindow?.earliestExit ?? 0)
        guard continuousMixEnabled, !outgoing.isLooping, !activeEmergencyMode,
              let protection = soloProtection,
              outgoing.url.map(Self.trackIdentity) == protection.identity else { return earliest }
        let soloSeconds = bestChoice && !conservativeChoice
            ? 40 : MixQualityPolicy.minimumSoloSeconds(average: continuousDuration)
        let protectedEnd = protection.start + soloSeconds
            * max(outgoing.waveformPlaybackRate, 0.01)
        // EOF safety wins over the solo preference, but cannot add minutes of
        // waiting. Ordinary long blends must fit after the protected solo run.
        return max(earliest, min(protectedEnd, outgoing.duration - beat * 70))
    }

    func permitsMixLength(_ bars: Int, outgoing: MixPlanningDeck) -> Bool {
        if let requiredTransitionBars, bars != requiredTransitionBars { return false }
        guard maximumTransitionBars.map({ bars <= $0 }) != false else { return false }
        return bestChoice || !continuousMixEnabled || activeEmergencyMode || bars <= 16
            || MixQualityPolicy.allowsEntrance(bars: bars,
                bpm: outgoing.effectiveBPM ?? outgoing.bpm ?? 120, average: continuousDuration)
    }

    func incomingExitEvaluation(outgoing: MixPlanningDeck, incoming: MixPlanningDeck) -> IncomingExitEvaluation? {
        guard continuousMixEnabled, !activeEmergencyMode, let bpm = incoming.bpm, bpm > 0 else { return nil }
        let rate = (outgoing.effectiveBPM ?? outgoing.bpm ?? bpm) / bpm
        let soloSeconds = bestChoice && !conservativeChoice
            ? 40 : MixQualityPolicy.minimumSoloSeconds(average: continuousDuration)
        return IncomingExitEvaluation(map: IncomingExitMap(duration: incoming.duration, bpm: bpm,
            grid: incoming.beatGridMap, audio: incoming.audioIntelligence, rate: rate), rate: rate,
            target: MagicMixAutomationMath.continuousPlaybackSeconds(sequenceIndex: completedMixCount + 1, average: continuousDuration),
            solo: soloSeconds, bestChoice: bestChoice)
    }

    func mayConsiderTechno(_ outgoing: MixPlanningDeck, _ incoming: MixPlanningDeck) -> Bool {
        min(technoGenreAffinity(outgoing.genre), technoGenreAffinity(incoming.genre)) >= 0.72
    }

    func sustainedEnergyDelta(outgoing: MagicMixHeatSnapshot, incoming: MagicMixHeatSnapshot,
                                      following: MagicMixHeatSnapshot) -> Double {
        MixQualityPolicy.energyDelta(outgoing: outgoing, incoming: incoming, following: following, intent: mixEnergy)
    }

    func outgoingPhrasePreferences(candidateID: String) -> [PhraseKind] {
        if bestChoice && conservativeChoice { return [.breakdown, .outro, .verse, .build, .chorus, .drop, .intro] }
        if bestChoice {
            // Sparse-analysis fallback must not inherit the old neutral
            // preference for an outro once the timing cost has been removed.
            if mixEnergy.isHeating { return [.build, .breakdown, .verse, .chorus, .drop, .outro, .intro] }
            if mixEnergy == .cool { return [.breakdown, .verse, .build, .chorus, .drop, .outro, .intro] }
            return [.chorus, .breakdown, .build, .verse, .drop, .outro, .intro]
        }
        switch mixEnergy {
        case .heat, .doubleHeat:
            return [.breakdown, .outro, .build, .verse, .chorus, .drop, .intro]
        case .cool:
            return [.breakdown, .outro, .verse, .build, .intro, .chorus, .drop]
        case .neutral:
            let alternate = deterministicFraction(candidateID + "-outgoing") > 0.5
            return alternate
                ? [.drop, .chorus, .breakdown, .outro, .build, .verse, .intro]
                : [.outro, .build, .breakdown, .chorus, .drop, .verse, .intro]
        }
    }

    func incomingPhrasePreferences(candidateID: String) -> [PhraseKind] {
        if bestChoice && conservativeChoice { return [.intro, .breakdown, .verse, .build, .chorus, .drop, .outro] }
        if mixEnergy.isHeating { return [.drop, .chorus, .build, .verse, .intro, .breakdown, .outro] }
        if mixEnergy == .cool { return [.breakdown, .verse, .intro, .build, .chorus, .outro, .drop] }
        let rotations: [[PhraseKind]] = [
            [.build, .chorus, .verse, .intro, .drop, .breakdown, .outro],
            [.drop, .chorus, .build, .verse, .intro, .breakdown, .outro],
            [.chorus, .verse, .build, .drop, .intro, .breakdown, .outro],
            [.intro, .verse, .chorus, .build, .drop, .breakdown, .outro]
        ]
        let seed = continuousMixEnabled
            ? completedMixCount
            : Int(deterministicFraction(candidateID + "-entry") * Double(rotations.count))
        return rotations[seed % rotations.count]
    }

    func phraseAlignedHandoff(proposed: Double, bars: Int) -> Double {
        TransitionHandoff.alignedFraction(proposed: proposed, bars: bars)
    }

    /// Adapt the shared wall-time pacing preference to source-position cost.
    func fallbackTimingCost(start: Double, target: Double?, earliest: Double, outgoing: MixPlanningDeck) -> Double {
        if bestChoice {
            let bpm = max(outgoing.bpm ?? 120, 1)
            return BestMixOpportunity.waitingCost(start: start, earliest: earliest,
                rate: outgoing.waveformPlaybackRate, bpm: bpm, conservative: conservativeChoice) * (60 / bpm) * 200
        }
        guard let target else { return max(start - earliest, 0) }
        let beat = 60 / max(outgoing.bpm ?? 120, 1), rate = max(outgoing.waveformPlaybackRate, 0.01)
        // Source-only cost is not a normalized complete-overlap score.
        return MixCadencePolicy.penalty(deviation: (start - target) / rate, beatSeconds: beat / rate) * beat * 200
    }

    /// An edge-to-edge transfer remains possible when it really scores best,
    /// but removing the clock must not make a quiet outro/intro pair the easy
    /// winner every time. Musical boundaries elsewhere compete on equal time
    /// footing; this is a small arrangement preference, not an EOF veto.
    func routineEdgePenalty(outgoingKind: PhraseKind?, incomingKind: PhraseKind?,
                            start: Double, entry: Double, outgoing: MixPlanningDeck, incoming: MixPlanningDeck) -> Double {
        guard bestChoice, !conservativeChoice else { return 0 }
        let tail = outgoingKind == .outro || start > outgoing.duration * 0.85
        let head = incomingKind == .intro || entry < incoming.duration * 0.12
        return tail && head ? 0.06 : 0
    }

    /// Places the main bass/leadership exchange on a real structural change,
    /// not merely at the start of an arbitrary eight-bar block. The mix itself
    /// begins `duration * handoff` source seconds earlier so the incoming layers can
    /// establish a relationship before that boundary arrives.
    func musicalTransitionStart(
        outgoing: MixPlanningDeck,
        duration: TimeInterval,
        handoff: Double,
        earliest: TimeInterval,
        latest: TimeInterval,
        targetStart: TimeInterval?
    ) -> TimeInterval? {
        guard latest >= earliest,
              let bpm = outgoing.bpm, bpm > 0 else { return nil }
        let beat = 60 / bpm
        let timedPreferences: [PhraseKind] = switch mixEnergy {
        case .heat, .doubleHeat: [.breakdown, .outro, .build, .verse, .chorus, .drop, .intro]
        case .neutral: [.outro, .breakdown, .build, .chorus, .drop, .verse, .intro]
        case .cool: [.breakdown, .outro, .verse, .build, .intro, .chorus, .drop]
        }
        let preferences = bestChoice ? outgoingPhrasePreferences(candidateID: "musical-exit") : timedPreferences
        var choices: [(start: TimeInterval, score: Double)] = []
        for (previous, section) in zip(outgoing.phraseSections, outgoing.phraseSections.dropFirst()) {
            let contrast = abs(section.energy - previous.energy)
            let structuralKind = section.kind == .drop || section.kind == .build
                || section.kind == .breakdown || section.kind == .outro
            guard section.kind != previous.kind || contrast >= 0.07 || structuralKind else { continue }
            let start = alignedBarTime(
                section.start - duration * handoff,
                deck: outgoing,
                rule: .toNearestOrAwayFromZero
            )
            guard start >= earliest, start <= latest,
                  !handoffViolatesOutgoingDrop(outgoing: outgoing, handoffTime: start + duration * handoff) else { continue }
            let rank = preferences.firstIndex(of: section.kind) ?? preferences.count
            let timing = fallbackTimingCost(start: start, target: targetStart, earliest: earliest, outgoing: outgoing)
            let score = MixPlacementScorer.sourceCost(evidence: .boundary, timing: timing,
                rank: rank, beat: beat, vocal: vocalScore(outgoing.audioIntelligence, at: section.start), contrast: contrast)
            choices.append((start, score))
        }
        for boundary in screeningOutgoingBoundaries ?? structuralBoundaries(for: outgoing) where boundary.cue != nil {
            let start = alignedBarTime(
                boundary.time - duration * handoff, deck: outgoing, rule: .toNearestOrAwayFromZero
            )
            guard start >= earliest, start <= latest,
                  !handoffViolatesOutgoingDrop(outgoing: outgoing, handoffTime: start + duration * handoff) else { continue }
            let rank = preferences.firstIndex(of: boundary.after.kind) ?? preferences.count
            let cueBonus = boundary.cue?.bonus(incoming: false) ?? 0
            let score = MixPlacementScorer.sourceCost(evidence: .boundary,
                timing: fallbackTimingCost(start: start, target: targetStart, earliest: earliest, outgoing: outgoing),
                rank: rank, beat: beat, vocal: vocalScore(outgoing.audioIntelligence, at: boundary.time),
                contrast: abs(boundary.after.energy - boundary.before.energy), cueBonus: cueBonus)
            choices.append((start, score))
        }
        return choices.min(by: { $0.score < $1.score })?.start
    }

    func alignedBarTime(
        _ time: TimeInterval,
        deck: MixPlanningDeck,
        rule: FloatingPointRoundingRule
    ) -> TimeInterval {
        if let grid = deck.beatGridMap, grid.isUsable {
            return grid.alignedBarTime(near: time, rule: rule)
        }
        guard let bpm = deck.bpm, bpm > 0 else { return time }
        let barDuration = 4 * 60 / bpm
        let barIndex = ((time - deck.downbeatOffset) / barDuration).rounded(rule)
        return deck.downbeatOffset + barIndex * barDuration
    }

    func transitionGridFit(
        outgoing: MixPlanningDeck,
        outgoingStart: TimeInterval,
        incoming: MixPlanningDeck,
        incomingStart: TimeInterval,
        bars: Int
    ) -> BeatGridTransitionFit? {
        guard let outgoingGrid = outgoing.beatGridMap,
              let incomingGrid = incoming.beatGridMap else { return nil }
        return BeatGridTransitionPreflight.assess(
            outgoing: outgoingGrid,
            outgoingStart: outgoingStart,
            incoming: incomingGrid,
            incomingStart: incomingStart,
            beats: bars * 4
        )
    }

    func transitionGridPenalty(_ fit: BeatGridTransitionFit?) -> Double {
        guard let fit, fit.confidence >= 0.30 else { return 0 }
        let confidenceWeight = min(max((fit.confidence - 0.30) / 0.55, 0), 1)
        return min(abs(fit.driftSeconds) / 0.080, 1) * 0.18 * confidenceWeight
    }

    func dropAlignedPlacement(
        outgoing: MixPlanningDeck,
        incoming: MixPlanningDeck,
        duration: TimeInterval,
        incomingRate: Double,
        handoff: Double,
        earliest: TimeInterval,
        latest: TimeInterval,
        targetStart: TimeInterval?
    ) -> (start: TimeInterval, entry: TimeInterval, heatLift: Double)? {
        let outgoingDrops = outgoing.phraseSections.filter { $0.kind == .drop }
        let incomingDrops = incoming.phraseSections.filter { $0.kind == .drop }
        guard !outgoingDrops.isEmpty, !incomingDrops.isEmpty,
              let outgoingBPM = outgoing.bpm, outgoingBPM > 0,
              let incomingBPM = incoming.bpm, incomingBPM > 0 else { return nil }
        let maximumStart = min(outgoingCompletionLimit(outgoing) - duration, latest)
        let maximumEntry = incoming.duration
            - duration * incomingRate
            - incomingPostMixSourceRunway(incomingRate: incomingRate,
                bars: Int((duration * outgoingBPM / 240).rounded()))
        var placements: [(start: TimeInterval, entry: TimeInterval, heatLift: Double, score: Double)] = []
        for outgoingDrop in outgoingDrops {
            let start = alignedBarTime(outgoingDrop.start - duration * handoff,
                deck: outgoing, rule: .toNearestOrAwayFromZero)
            guard start >= earliest, start <= maximumStart,
                  abs(start + duration * handoff - outgoingDrop.start) <= 60 / outgoingBPM * 0.55 else { continue }
            let outgoingHeat = heatSnapshot(phraseProfile(outgoing.audioIntelligence, at: outgoingDrop.start),
                fallback: outgoing.audioIntelligence)
            for incomingDrop in incomingDrops {
                let entry = alignedBarTime(incomingDrop.start - duration * handoff * incomingRate,
                    deck: incoming, rule: .toNearestOrAwayFromZero)
                guard entry >= 0, entry <= maximumEntry,
                      abs(entry + duration * handoff * incomingRate - incomingDrop.start) <= 60 / incomingBPM * 0.55 else { continue }
                let timing = fallbackTimingCost(start: start, target: targetStart, earliest: earliest, outgoing: outgoing)
                let incomingHeat = heatSnapshot(
                    phraseProfile(incoming.audioIntelligence, at: incomingDrop.start),
                    fallback: incoming.audioIntelligence
                )
                let followingHeat = heatSnapshot(
                    phraseProfile(
                        incoming.audioIntelligence,
                        at: min(incomingDrop.end + 0.01, incoming.duration)
                    ),
                    fallback: incoming.audioIntelligence
                )
                let heatLift = sustainedEnergyDelta(
                    outgoing: outgoingHeat,
                    incoming: incomingHeat,
                    following: followingHeat
                )
                let vocals = vocalProfile(
                    outgoing: outgoing.audioIntelligence,
                    outgoingStart: start,
                    incoming: incoming.audioIntelligence,
                    incomingStart: entry,
                    duration: duration,
                    incomingRate: incomingRate
                )
                let score = MixPlacementScorer.dropAlignmentCost(timing: timing,
                    energyDifference: outgoingDrop.energy - incomingDrop.energy, heatLift: heatLift,
                    requiredLift: MagicMixAutomationMath.minimumAudibleHeatLift(from: MagicMixAutomationMath.heatIntensity(outgoingHeat)),
                    intent: mixEnergy, vocalOverlap: vocals.overlap)
                placements.append((start, entry, heatLift, score))
            }
        }
        return placements.min(by: { $0.score < $1.score }).map { ($0.start, $0.entry, $0.heatLift) }
    }
}
