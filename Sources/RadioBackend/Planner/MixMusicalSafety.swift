// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Musical vetoes are independent of ranking: energy/key preferences cannot
/// purchase a known clash. Unknown measurements are not proof of safety.
enum MixMusicalSafety {
    enum Mode: String, Equatable, Sendable { case standard, conservative, emergency }

    static func incompatible(_ outgoing: MixPlanningDeck, _ incoming: MixPlanningDeck) -> Bool {
        guard let a = outgoing.musicalKey.flatMap(CamelotKey.init),
              let b = incoming.musicalKey.flatMap(CamelotKey.init) else { return false }
        return !a.isCompatible(with: b)
    }

    static func keyUnknown(_ deck: MixPlanningDeck) -> Bool {
        guard deck.musicalKey.flatMap(CamelotKey.init) != nil else { return true }
        return deck.keyConfidence.map { !$0.isFinite || $0 < 0.65 } ?? false
    }

    static func conflictingBass(_ outgoing: MixPlanningDeck, _ incoming: MixPlanningDeck) -> Bool {
        guard let a = outgoing.stemDerived?.bassPattern, let b = incoming.stemDerived?.bassPattern,
              a.confidence >= 0.7, b.confidence >= 0.7 else { return false }
        return a.conflicts(with: b)
    }

    static func rejection(plan: TransitionEnvelope.TransitionPlan, outgoing: MixPlanningDeck,
                          incoming: MixPlanningDeck, source: TransitionEnvelope.DeckControls,
                          intensity: MagicMixIntensity) -> String? {
        guard !plan.isEmergency, let bpm = outgoing.bpm, bpm > 0 else { return nil }
        let beat = 60 / bpm, duration = Double(plan.bars * 4) * beat
        let transfer = (plan.vocalArrangement?.transfer ?? plan.handoff.sourceCutProgress ?? plan.bassHandoff) * duration
        let rate = bpm / max(incoming.bpm ?? bpm, 1)
        // Protect line endings even when there is only one singer. Overlap
        // avoidance alone does not prevent muting an outgoing solo mid-line.
        func insideLine(_ audio: TrackAudioIntelligence?, at time: Double, margin: Double) -> Bool {
            guard let regions = audio?.vocalRegions else { return false }
            return regions.contains { time > $0.start + margin && time < $0.end - margin }
        }
        if insideLine(outgoing.audioIntelligence, at: plan.startTime + transfer, margin: beat * 0.5) {
            return "outgoing vocal line would be interrupted"
        }
        let incomingVoiceEntry = plan.vocalArrangement?.needsVocalSeparation == true ? transfer : 0
        if insideLine(incoming.audioIntelligence, at: plan.incomingEntryTime + incomingVoiceEntry * rate, margin: beat * rate) {
            return "incoming vocal would enter mid-line"
        }
        if plan.percussionBridge,
           insideLine(outgoing.audioIntelligence,
                at: plan.startTime + max(plan.bassHandoff * duration - beat * 32, 0), margin: beat * 0.5) {
            return "percussion bridge would withdraw an unfinished vocal"
        }
        let wrongKey = incompatible(outgoing, incoming)
        let uncertainKey = plan.musicalSafety == .conservative && (keyUnknown(outgoing) || keyUnknown(incoming))
        let measuredVoices = outgoing.audioIntelligence?.vocalRegions?.isEmpty == false
            && incoming.audioIntelligence?.vocalRegions?.isEmpty == false
        guard wrongKey || uncertainKey || measuredVoices else { return nil }
        // A conservative mid-band audibility proxy, not note recognition.
        // Unlike a track-wide key ban, a filtered/percussive bridge can pass.
        let count = max(48, plan.bars * 4)
        let step = duration / Double(count)
        var longest = 0.0, run = 0.0, voiceRun = 0.0, longestVoice = 0.0
        let loop = plan.style == .loopOut
            ? AuditionLoopSequence(bars: plan.bars, handoff: plan.bassHandoff, beatSeconds: beat) : nil
        for i in 0..<count {
            let progress = (Double(i) + 0.5) / Double(count)
            let frame = TransitionEnvelope.frame(progress: progress,
                plan: plan, source: source, intensity: intensity)
            // A tail-passing mixer fader is not a still-playing source. This
            // gate assesses dry tonal overlap; PCM separately renders FX tails.
            let a = plan.handoff.sourceHasStopped(at: progress) ? 0
                : Double(frame.outgoing.gain / max(source.gain, 0.01)) * pow(10, Double(frame.outgoing.midEQ) / 20)
            let b = Double(frame.incoming.gain / max(plan.performance.incomingTargetGain, 0.01)) * pow(10, Double(frame.incoming.midEQ) / 20)
            if min(a, b) > 0.25 { run += step; longest = max(longest, run) } else { run = 0 }
            let time = (Double(i) + 0.5) * step
            if measuredVoices, min(a * Double(frame.outgoing.stemVocalGain ?? 1),
                                   b * Double(frame.incoming.stemVocalGain ?? 1)) > 0.25,
               (outgoing.audioIntelligence?.vocalEvidence(at: plan.startTime + (loop?.sourceTime(at: time) ?? time)) ?? 0) >= 0.48,
               (incoming.audioIntelligence?.vocalEvidence(at: plan.incomingEntryTime + time * rate) ?? 0) >= 0.48 {
                voiceRun += step; longestVoice = max(longestVoice, voiceRun)
            } else { voiceRun = 0 }
        }
        let allowed = beat * (plan.musicalSafety == .conservative ? 2 : 4)
        if measuredVoices, longestVoice > allowed { return "sustained audible vocal overlap" }
        if uncertainKey, longest > allowed { return "key uncertain for sustained tonal overlap" }
        return wrongKey && longest > allowed ? "incompatible keys remain audible together" : nil
    }
}

/// A planned upper-percussion entrance, not an added effect or transport jump.
/// LOW ownership is still the existing low-end score. This only clears the
/// incoming body until the old body has withdrawn, then opens it over four bars
/// BEFORE bass handoff. It must be fully present when it takes over.
enum PercussionBridge {
    static func shape(progress p: Double, plan: TransitionEnvelope.TransitionPlan,
                      outgoing: inout DeckAutomationFrame, incoming: inout DeckAutomationFrame) {
        let bar = 1 / Double(max(plan.bars, 1)), handoff = plan.bassHandoff
        let out = Float(MagicMixAutomationMath.finesseProgress(p,
            start: max(handoff - 8 * bar, 0), end: max(handoff - 4 * bar, bar)))
        let entry = Float(MagicMixAutomationMath.finesseProgress(p,
            start: max(handoff - 4 * bar, bar), end: handoff))
        outgoing.midEQ += (min(outgoing.midEQ, -18) - outgoing.midEQ) * out
        incoming.midEQ = min(incoming.midEQ, -18 * (1 - entry))
        incoming.filter = max(incoming.filter, 0.28 * (1 - entry))
        // Keep high percussion present, not a fader-muted first half.
        // Existing gain, HIGH and headroom choreography remain authoritative.
    }
}
