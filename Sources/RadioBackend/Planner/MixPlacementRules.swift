// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Rejections and penalties layered on the shared placement scorer: the
/// outgoing drop guard (always on), the bass-pattern gate and penalty for
/// long layers, the whole-overlap structure penalty and the same-kind
/// section merge they all read. Pure functions; the planner wrappers below
/// read the feature switches and the deck snapshots, and `finalEligibility`
/// is the check every plan passes before it leaves the planner.
enum MixHandoffRules {
    /// Bars before an outgoing drop in which no handoff may sit.
    static let dropApproachBars = 8.0
    /// Bars into an outgoing drop that are its payoff. Beyond them the drop
    /// has established and the measured exit opportunities (build 305) decide;
    /// an analyzer can label a uniform six-minute record as one "drop".
    static let dropPayoffBars = 8.0
    static let layeredStyles: Set<MagicMixStyle> = [.layeredBlend, .invisibleBlend, .technoLayer, .mosaic]

    /// Automatic cue points share a bar position inside the standard 16-bar
    /// DJ phrase cycle. Beat one alone is not enough: bar 4 into one record
    /// against bar 1 into another is beat-synced but phrase-shifted.
    /// Return nil when meter evidence cannot identify the cycle reliably; the
    /// existing meter/style policy handles that uncertainty separately.
    static func phraseAlignmentRejection(outgoingGrid: BeatGridMap?, outgoingTime: Double,
                                         incomingGrid: BeatGridMap?, incomingTime: Double) -> String? {
        guard MeterMixPolicy.hasReliableMeter(outgoingGrid),
              MeterMixPolicy.hasReliableMeter(incomingGrid),
              let outgoingGrid, let incomingGrid,
              outgoingTime.isFinite, incomingTime.isFinite else { return nil }
        guard let shortest = phraseOffset(outgoingGrid, outgoingTime, incomingGrid, incomingTime) else {
            return "phrase alignment gate: an automatic cue point is not on a bar boundary"
        }
        guard shortest != 0 else { return nil }
        return "phrase alignment gate: cue points differ by \(shortest) bar\(shortest == 1 ? "" : "s") on the 16-bar phrase cycle"
    }

    // Validate both complete grids once per search, not for every cue pair.
    // Keep the final eligibility check independent of candidate generation.
    static func retainAligned(_ placements: inout [MixPlanner.MusicalPlacement],
                              outgoing: BeatGridMap?, incoming: BeatGridMap?) {
        guard let outgoing, let incoming, MeterMixPolicy.hasReliableMeter(outgoing),
              MeterMixPolicy.hasReliableMeter(incoming) else { return }
        placements.removeAll { phraseOffset(outgoing, $0.start, incoming, $0.entry) != 0 }
    }

    private static func phraseOffset(_ outgoingGrid: BeatGridMap, _ outgoingTime: Double,
                                     _ incomingGrid: BeatGridMap, _ incomingTime: Double) -> Int? {
        let toleranceBars = 0.55 / 4.0
        func barOrdinal(_ grid: BeatGridMap, _ time: Double) -> Int? {
            let coordinate = (grid.beat(at: time) - Double(grid.downbeatBeatIndex)) / 4
            let rounded = coordinate.rounded()
            guard coordinate.isFinite, abs(coordinate - rounded) <= toleranceBars,
                  rounded >= Double(Int.min), rounded <= Double(Int.max) else { return nil }
            return Int(rounded)
        }
        guard let outgoingBar = barOrdinal(outgoingGrid, outgoingTime),
              let incomingBar = barOrdinal(incomingGrid, incomingTime) else { return nil }
        let phraseBars = 16
        func residue(_ bar: Int) -> Int { (bar % phraseBars + phraseBars) % phraseBars }
        let displacement = (residue(incomingBar) - residue(outgoingBar) + phraseBars) % phraseBars
        return min(displacement, phraseBars - displacement)
    }

    /// Same rule over an already merged event timeline (`MixPlanningDeck.mergedPhraseEvents`).
    static func handoffViolatesOutgoingDrop(handoffTime: Double, events: [PhraseSection],
                                            barDuration: Double, tolerance: Double) -> Bool {
        guard handoffTime.isFinite, barDuration.isFinite, barDuration > 0 else { return false }
        for section in events where section.kind == .drop {
            if abs(handoffTime - section.start) <= tolerance { continue }
            let payoffEnd = min(section.start + dropPayoffBars * barDuration, section.end)
            if handoffTime > section.start - dropApproachBars * barDuration + tolerance,
               handoffTime < payoffEnd - tolerance {
                return true
            }
        }
        return false
    }

    /// Consecutive same-kind sections are one musical event. An analyzer that
    /// splits a 64-bar drop into two 32-bar "drop" sections has not found a
    /// second drop, so the drop guard, the anchored generators and the
    /// whole-overlap penalty read the merged run: runs of adjacent sections
    /// with the same kind whose boundaries touch within half a bar become one
    /// section spanning the run, with its duration-weighted energy.
    static func musicalEvents(from sections: [PhraseSection], barDuration: Double) -> [PhraseSection] {
        let sorted = sections.sorted { $0.start < $1.start }
        let gap = barDuration.isFinite && barDuration > 0 ? barDuration * 0.5 : 0
        var result: [PhraseSection] = []
        for section in sorted {
            if let previous = result.last, previous.kind == section.kind,
               section.start - previous.end <= gap, section.start >= previous.start {
                let end = max(previous.end, section.end)
                let previousLength = max(previous.end - previous.start, 0)
                let length = max(section.end - section.start, 0)
                let total = previousLength + length
                let energy = total > 0
                    ? (previous.energy * previousLength + section.energy * length) / total
                    : (previous.energy + section.energy) * 0.5
                result[result.count - 1] = PhraseSection(start: previous.start, end: end, kind: previous.kind, energy: energy)
            } else {
                result.append(section)
            }
        }
        return result
    }

    /// Bars beyond which a confidently measured on-beat/offbeat conflict is a
    /// hard rejection for the layered styles; shorter layers are penalised.
    static let bassPatternRejectBars = 32
    /// Confidence in both patterns below which the gate is only a penalty.
    static let bassPatternRejectConfidence = 0.7
    /// Confidence in both patterns below which the gate says nothing at all.
    static let bassPatternEvidenceConfidence = 0.5
    /// Penalty per unit of confidence product for a conflicting layer of 17–32
    /// bars (or a low-confidence longer one): the PCM audition then decides.
    static let bassPatternPenaltyWeight = 0.06

    /// Build 328: a bass-heavy incoming section brought in under a still-full
    /// outgoing before the handoff (an incoming drop under the outgoing's
    /// peak) is charged in proportion to the descriptor audition's measured
    /// exposure. Placements whose incoming bass enters on the outgoing's
    /// breakdown measure zero and are preferred.
    /// `exposure` is a mean over the pre-handoff frames, so a six-bar trade
    /// of a drop under a full outgoing reads about 0.03–0.06; the penalty
    /// reaches its full 0.15 at 0.15.
    static let preHandoffBassExposureWeight = 0.15
    static let preHandoffBassExposureFullScale = 0.15
    static func preHandoffBassExposurePenalty(_ exposure: Double) -> Double {
        guard exposure.isFinite, exposure > 0 else { return 0 }
        return min(exposure / preHandoffBassExposureFullScale, 1) * preHandoffBassExposureWeight
    }

    /// A whole-record bass class says nothing about a passage with no bass.
    /// Only continuous coverage exempts the window. A bass-free first half
    /// says nothing about simultaneous basslines during the second half.
    static func bassFreePassage(_ structure: StemStructure?, window: ClosedRange<Double>?) -> Bool {
        guard let structure, let window, window.upperBound > window.lowerBound else { return false }
        var end = window.lowerBound
        for region in structure.regions.filter(\.bassAbsent).sorted(by: { $0.start < $1.start }) {
            guard region.end > end else { continue }
            if region.start > end + 0.05 { return false }
            end = max(end, region.end)
            if end >= window.upperBound { return true }
        }
        return false
    }

    /// On-beat against offbeat bass gallops once the layer outlasts two
    /// phrases and both patterns are measured confidently. Shorter overlaps,
    /// less certain measurements and swap styles keep one low-end owner and
    /// remain, carrying `bassPatternPenalty` instead of a veto.
    static func bassPatternGateRejects(outgoing: BassPatternClassification?, incoming: BassPatternClassification?,
                                       bars: Int, style: MagicMixStyle) -> Bool {
        guard bars > bassPatternRejectBars, layeredStyles.contains(style), let outgoing, let incoming,
              outgoing.confidence >= bassPatternRejectConfidence,
              incoming.confidence >= bassPatternRejectConfidence else { return false }
        return outgoing.conflicts(with: incoming)
    }

    /// Local, confidence-weighted evidence for a conflicting layer longer than
    /// a phrase: `0.06 × outgoing confidence × incoming confidence`, at most
    /// 0.06. Zero for swap styles, 16 bars and under, or either confidence
    /// under 0.5. Callers that reject via `bassPatternGateRejects` need not
    /// also charge it.
    static func bassPatternPenalty(outgoing: BassPatternClassification?, incoming: BassPatternClassification?,
                                   bars: Int, style: MagicMixStyle) -> Double {
        guard bars > 16, layeredStyles.contains(style), let outgoing, let incoming,
              outgoing.confidence >= bassPatternEvidenceConfidence,
              incoming.confidence >= bassPatternEvidenceConfidence,
              outgoing.conflicts(with: incoming) else { return 0 }
        return bassPatternPenaltyWeight * min(outgoing.confidence, 1) * min(incoming.confidence, 1)
    }

    /// Same scoring over an already sorted energy timeline (`MixPlanningDeck.energyTimeline`).
    static func wholeOverlapPenalty(sortedSections events: [PhraseSection], start: Double, duration: Double,
                                    handoffTime: Double, barDuration: Double, threshold: Double = 0.12) -> Double {
        guard duration > 0, barDuration > 0 else { return 0 }
        let end = start + duration
        var penalty = 0.0
        // Build 323: the energy timeline is read section by section. Merged
        // labels are for event detection; two consecutive "drop" labels with a
        // real energy step are still a step the room hears. A same-kind
        // boundary needs the full threshold and earns no label credit.
        for (previous, section) in zip(events, events.dropFirst()) {
            let time = section.start
            guard time > start + barDuration * 0.5, time < end - barDuration * 0.5 else { continue }
            let distanceBars = abs(time - handoffTime) / barDuration
            guard distanceBars > 1 else { continue }
            // Labels alone are not evidence: a drop or breakdown label needs
            // at least half the energy step; other labels need the full step.
            let energyChange = abs(section.energy - previous.energy)
            let structural = section.kind != previous.kind
                && [section.kind, previous.kind].contains(where: { $0 == .breakdown || $0 == .drop })
            guard energyChange > (structural ? threshold * 0.5 : threshold) else { continue }
            let magnitude = min(max(energyChange, structural ? 0.2 : 0), 0.5)
            let distanceScale = min(distanceBars / max(duration / barDuration * 0.5, 1), 1)
            penalty += magnitude * distanceScale * 0.3
        }
        return min(penalty, 0.15)
    }
}

extension MixPlanner {
    /// The deck's phrase sections with consecutive same-kind runs merged:
    /// see `MixHandoffRules.musicalEvents(from:barDuration:)`.
    func musicalEvents(_ deck: MixPlanningDeck) -> [PhraseSection] {
        if let prepared = deck.mergedPhraseEvents { return prepared }
        let barDuration = deck.bpm.map { $0 > 0 ? 240 / $0 : 0 } ?? 0
        return MixHandoffRules.musicalEvents(from: deck.phraseSections, barDuration: barDuration)
    }

    /// Hard rule, no switch: see `MixHandoffRules.handoffViolatesOutgoingDrop`.
    func handoffViolatesOutgoingDrop(outgoing: MixPlanningDeck, handoffTime: Double) -> Bool {
        guard let bpm = outgoing.bpm, bpm > 0 else { return false }
        let beat = 60 / bpm
        return MixHandoffRules.handoffViolatesOutgoingDrop(handoffTime: handoffTime,
            events: musicalEvents(outgoing), barDuration: beat * 4, tolerance: beat * 0.55)
    }

    func bassPatternGateRejects(outgoing: MixPlanningDeck, incoming: MixPlanningDeck, bars: Int, style: MagicMixStyle,
                                outgoingWindow: ClosedRange<Double>? = nil,
                                incomingWindow: ClosedRange<Double>? = nil) -> Bool {
        guard experimental.contains(.bassPatternGate),
              !MixHandoffRules.bassFreePassage(outgoing.stemDerived?.structure, window: outgoingWindow),
              !MixHandoffRules.bassFreePassage(incoming.stemDerived?.structure, window: incomingWindow) else { return false }
        // A bridge will be rendered with its actual low/mid staging; it must
        // pass the sustained PCM gate and cannot use the decoder fallback.
        if experimental.contains(.percussionBridges),
           [.invisibleBlend, .layeredBlend, .technoLayer, .mosaic, .bassSwap, .filterDissolve].contains(style) { return false }
        return MixHandoffRules.bassPatternGateRejects(outgoing: outgoing.stemDerived?.bassPattern,
            incoming: incoming.stemDerived?.bassPattern, bars: bars, style: style)
    }

    /// Score penalty for a conflicting bass layer the gate lets through.
    func bassPatternPenalty(outgoing: MixPlanningDeck, incoming: MixPlanningDeck, bars: Int, style: MagicMixStyle,
                            outgoingWindow: ClosedRange<Double>? = nil,
                            incomingWindow: ClosedRange<Double>? = nil) -> Double {
        guard experimental.contains(.bassPatternGate),
              !MixHandoffRules.bassFreePassage(outgoing.stemDerived?.structure, window: outgoingWindow),
              !MixHandoffRules.bassFreePassage(incoming.stemDerived?.structure, window: incomingWindow) else { return 0 }
        return (bestChoice && conservativeChoice ? 1.5 : 1) * MixHandoffRules.bassPatternPenalty(outgoing: outgoing.stemDerived?.bassPattern,
            incoming: incoming.stemDerived?.bassPattern, bars: bars, style: style)
    }

    /// The parts of each record the overlap actually plays.
    func overlapWindows(outgoing: MixPlanningDeck, start: Double, entry: Double, bars: Int,
                        incomingRate: Double) -> (outgoing: ClosedRange<Double>, incoming: ClosedRange<Double>)? {
        guard let bpm = outgoing.bpm, bpm > 0, bars > 0, start.isFinite, entry.isFinite,
              incomingRate.isFinite, incomingRate > 0 else { return nil }
        let duration = Double(bars) * 240 / bpm
        return (start...(start + duration), entry...(entry + duration * incomingRate))
    }

    /// The rules every plan must satisfy whichever search produced it: the
    /// outgoing drop guard (with the beat tolerance the searches use) and the
    /// confident bass-pattern gate for long layers. Returns the name of the
    /// failed rule, or nil when the plan is eligible. Emergency plans are
    /// exempt; they exist because nothing else fitted.
    func finalEligibility(plan: TransitionPlan, outgoing: MixPlanningDeck, incoming: MixPlanningDeck) -> String? {
        guard !plan.isEmergency, let bpm = outgoing.bpm, bpm > 0, plan.bars > 0 else { return nil }
        // A sequential fade has no audible overlap. Its source can retain the
        // selected musical exit without requiring the next track to share the
        // same phrase coordinate; that rule applies only to rhythmic overlap.
        if !plan.isSequentialFade, let issue = MixHandoffRules.phraseAlignmentRejection(
            outgoingGrid: outgoing.beatGridMap, outgoingTime: plan.startTime,
            incomingGrid: incoming.beatGridMap, incomingTime: plan.incomingEntryTime) {
            return issue
        }
        let handoffTime = plan.startTime + Double(plan.bars) * (240 / bpm) * plan.bassHandoff
        if handoffViolatesOutgoingDrop(outgoing: outgoing, handoffTime: handoffTime) {
            return "outgoing drop guard: the handoff would retire \(outgoing.title) inside or just before its drop"
        }
        // Build 324: the same overlap windows the searches used, so a
        // bass-free passage the search permitted is not vetoed here.
        let incomingRate = bpm / max(incoming.bpm ?? bpm, 1)
        let windows = overlapWindows(outgoing: outgoing, start: plan.startTime, entry: plan.incomingEntryTime,
                                     bars: plan.bars, incomingRate: incomingRate)
        if continuousMixEnabled, !plan.isSequentialFade,
           let outgoingAudio = outgoing.audioIntelligence, outgoingAudio.isCurrent,
           let incomingAudio = incoming.audioIntelligence, incomingAudio.isCurrent {
            let duration = Double(plan.bars) * 240 / bpm
            let halfBeat = 30 / bpm
            let outgoingHandoff = plan.startTime + duration * plan.bassHandoff
            let incomingEnd = plan.incomingEntryTime + duration * incomingRate
            let source = heatSnapshot(outgoingAudio,
                at: max(outgoingHandoff - halfBeat, plan.startTime))
            let destination = heatSnapshot(incomingAudio,
                at: max(incomingEnd - halfBeat * incomingRate, plan.incomingEntryTime))
            if let issue = MixQualityPolicy.handoffEnergyRejection(
                outgoing: source, incomingEnd: destination, intent: mixEnergy) {
                return issue
            }
        }
        if bassPatternGateRejects(outgoing: outgoing, incoming: incoming, bars: plan.bars, style: plan.style,
                                  outgoingWindow: windows?.outgoing, incomingWindow: windows?.incoming) {
            return "bass-pattern gate: a \(plan.bars)-bar \(plan.style.label) would layer opposite bass patterns"
        }
        return nil
    }

    /// The breakdown exception opens the incoming LOW in the final beat and
    /// leaves the outgoing LOW up through its release. Require bass-free
    /// evidence across that entire interval, not a label after the handoff.
    /// Measured stem structure, when enabled, takes precedence over labels.
    func outgoingBassLeaves(at time: TimeInterval, deck: MixPlanningDeck,
                            until requestedEnd: TimeInterval? = nil) -> Bool {
        guard time.isFinite, let bpm = deck.bpm, bpm > 0 else { return false }
        let start = max(time - 60 / bpm, 0)
        let end = requestedEnd ?? time + 240 / bpm
        guard end.isFinite, end > time else { return false }
        func covers(_ intervals: [(Double, Double)]) -> Bool {
            var through = start
            for (lower, upper) in intervals.sorted(by: { $0.0 < $1.0 }) {
                guard lower.isFinite, upper.isFinite, upper > lower else { return false }
                if upper <= through { continue }
                if lower > through + 0.000_001 { return false }
                through = upper
                if through >= end - 0.000_001 { return true }
            }
            return false
        }
        if experimental.contains(.stemStructure), let structure = deck.stemDerived?.structure {
            let relevant = structure.regions.filter { $0.start < end && $0.end > start }
            guard !relevant.contains(where: { !$0.bassAbsent }) else { return false }
            return covers(relevant.filter(\.bassAbsent).map { ($0.start, $0.end) })
        }
        // Without stems, a label alone is not permission to layer two full
        // lows. Require sustained, strongly reduced bass in the RGB evidence.
        guard covers(deck.phraseSections.filter { $0.kind == .breakdown }.map { ($0.start, $0.end) }),
              let intelligence = deck.audioIntelligence,
              intelligence.bassWeight.isFinite, intelligence.bassWeight > 0,
              let timeline = intelligence.transitionFrames else { return false }
        let ceiling = min(0.12, intelligence.bassWeight * 0.25)
        let frames = timeline.filter { $0.start < end && $0.end > start }
        guard !frames.contains(where: { !$0.bassWeight.isFinite || $0.bassWeight > ceiling }) else { return false }
        return covers(frames.map { ($0.start, $0.end) })
    }

    /// Kind of the moment measured from the separated stems, when
    /// `.stemStructure` is on and the record has been separated: `.intro`
    /// inside the stem-measured intro (0…introBars), `.outro` inside the
    /// stem-measured outro, `.breakdown` inside a stem-detected breakdown,
    /// nil elsewhere or without stem structure. Label kinds decide the rest.
    func stemKind(at time: TimeInterval, deck: MixPlanningDeck) -> PhraseKind? {
        guard experimental.contains(.stemStructure), let structure = deck.stemDerived?.structure,
              time.isFinite, let bpm = deck.bpm, bpm > 0 else { return nil }
        let bar = 240 / bpm
        let introEnd = structure.intro?.end ?? structure.introBars.map { deck.downbeatOffset + $0 * bar }
        if let introEnd, time >= 0, time < introEnd - bar * 0.25 { return .intro }
        let outroStart = structure.outro?.start ?? structure.outroBars.map { deck.duration - $0 * bar }
        if let outroStart, time >= outroStart - bar * 0.25, time <= deck.duration { return .outro }
        if structure.breakdowns.contains(where: { time >= $0.start - bar * 0.25 && time < $0.end - bar * 0.25 }) {
            return .breakdown
        }
        return nil
    }

    /// Long blends include section changes across the overlap. Conservative
    /// also assesses competing rhythms for every length, including 16 bars.
    func wholeOverlapPenalty(outgoing: MixPlanningDeck, incoming: MixPlanningDeck, start: Double, entry: Double,
                             bars: Int, handoff: Double, incomingRate: Double) -> Double {
        let conservative = conservativeOverlapPenalty(outgoing: outgoing, incoming: incoming,
            start: start, entry: entry, bars: bars, incomingRate: incomingRate)
        guard experimental.contains(.wholeOverlapScoring), bars >= 48,
              let bpm = outgoing.bpm, bpm > 0, let incomingBPM = incoming.bpm, incomingBPM > 0 else { return conservative }
        let barDuration = 240 / bpm
        let duration = Double(bars) * barDuration
        let source = MixHandoffRules.wholeOverlapPenalty(sortedSections: outgoing.energyTimeline, start: start,
            duration: duration, handoffTime: start + duration * handoff, barDuration: barDuration)
        let incomingDuration = duration * incomingRate
        let destination = MixHandoffRules.wholeOverlapPenalty(sortedSections: incoming.energyTimeline, start: entry,
            duration: incomingDuration, handoffTime: entry + incomingDuration * handoff, barDuration: 240 / incomingBPM)
        return min(source + destination, 0.15) + conservative
    }

    /// Best-choice only. When the outgoing was started at its intro and a
    /// musically acceptable exit completes inside the playtime window, later
    /// exits are dropped so the record does not also run to its outro.
    func introEntryCapped(_ placements: [MusicalPlacement], outgoing: MixPlanningDeck) -> [MusicalPlacement] {
        guard bestChoice, !conservativeChoice, !activeEmergencyMode, let bpm = outgoing.bpm, bpm > 0,
              let cap = MixCadencePolicy.introEntryCap(enteredAt: outgoing.enteredAtSeconds,
                currentTime: outgoing.currentTime, rate: outgoing.waveformPlaybackRate) else { return placements }
        let barDuration = 240 / bpm
        func completion(_ placement: MusicalPlacement) -> Double { placement.start + Double(placement.bars) * barDuration }
        guard placements.contains(where: { cap.accepts(completion: completion($0)) }) else { return placements }
        return placements.filter { completion($0) <= cap.latest }
    }
}
