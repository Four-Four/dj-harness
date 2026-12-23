// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// One authored gesture, prepared and auditioned with the whole transition.
/// Nothing is fired from a UI timer and no effects survive the score's end.
struct TransitionAccent: Sendable {
    enum Kind: Sendable { case vocalHint, rhythmCut }
    let kind: Kind
    let startBeat: Double
    let endBeat: Double
    let totalBeats: Double
    var mode: PerformanceTouches = .subtle

    func amount(at progress: Double) -> Double {
        guard mode != .none else { return 0 }
        let beat = progress * totalBeats
        if kind == .vocalHint {
            return smooth(beat, startBeat, startBeat + 1) * (1 - smooth(beat, endBeat - 1, endBeat))
        }
        // Leave the kick on each beat intact, then make one or four rounded
        // offbeat gaps. Never turn a whole phrase into a stutter effect.
        let positions = mode == .subtle ? [startBeat + 1] : (0..<mode.rhythmicCuts).map { startBeat + Double($0) }
        return positions.map {
            // Deeper cuts need wider shoulders, not a larger allowed gain
            // discontinuity. Keep the score within the existing slew guard.
            if mode == .more || mode == .cowbell {
                return smooth(beat, $0 + 0.22, $0 + 0.50) * (1 - smooth(beat, $0 + 0.64, $0 + 0.94))
            }
            return smooth(beat, $0 + 0.32, $0 + 0.44) * (1 - smooth(beat, $0 + 0.68, $0 + 0.86))
        }.max() ?? 0
    }

    func shape(progress: Double, source: TransitionEnvelope.DeckControls,
               target: Float, outgoing: inout DeckAutomationFrame, incoming: inout DeckAutomationFrame) {
        let amount = Float(amount(at: progress))
        guard amount > 0 else { return }
        if kind == .vocalHint {
            // A brief filtered phrase in a measured gap, not a seek to a
            // random word and not two complete singers competing.
            incoming.gain = max(incoming.gain, target * (mode == .cowbell ? 0.84 : (mode == .more ? 0.78 : 0.48)) * amount)
            incoming.midEQ += (max(incoming.midEQ, -1) - incoming.midEQ) * amount
            incoming.highEQ += (max(incoming.highEQ, -2) - incoming.highEQ) * amount
            outgoing.midEQ = min(outgoing.midEQ, source.mid - (mode == .cowbell ? 6 : (mode == .more ? 5 : 3)) * amount)
            outgoing.highEQ = min(outgoing.highEQ, source.high - (mode == .cowbell ? 4 : (mode == .more ? 3.5 : 2)) * amount)
        } else {
            outgoing.gain *= 1 - (mode == .cowbell ? 0.94 : (mode == .more ? 0.90 : 0.42)) * amount
        }
    }

    static func choose(plan: TransitionEnvelope.TransitionPlan, mode: PerformanceTouches,
                       outgoing: MixPlanningDeck, incoming: MixPlanningDeck, seed: UInt64,
                       sequence: Int, energy: MagicMixEnergy) -> Self? {
        guard mode != .none, !plan.isEmergency,
              ![.echoCut, .backspin, .brake, .dropSwitch].contains(plan.style),
              min(outgoing.beatGridMap?.confidence ?? 0, incoming.beatGridMap?.confidence ?? 0) >= 0.70,
              let voice = plan.vocalArrangement,
              outgoing.audioIntelligence?.vocalRegions != nil,
              incoming.audioIntelligence?.vocalRegions != nil else { return nil }
        // Spaced across the set; deterministic within this session and plan.
        guard sequence % mode.transitionSpacing == 0 else { return nil }
        let total = Double(plan.bars * 4), handoff = plan.bassHandoff * total
        for region in voice.incoming {
            let first = region.start / voice.beat, last = region.end / voice.beat
            guard first >= max(8, handoff - 32), last <= handoff - 8,
                  last - first >= 1, last - first <= (mode == .cowbell ? 16 : (mode == .more ? 12 : 6)),
                  !voice.outgoing.contains(where: { $0.end > region.start - voice.beat * 2
                    && $0.start < region.end + voice.beat * 2 }) else { continue }
            return Self(kind: .vocalHint, startBeat: first - 1, endBeat: last + 1,
                totalBeats: total, mode: mode)
        }
        guard energy != .cool,
              plan.incomingBoundaryKind == .drop || (mode != .subtle && plan.incomingBoundaryKind == .chorus),
              (outgoing.beatGridMap?.downbeatConfidence ?? 0) >= 0.55,
              (incoming.beatGridMap?.downbeatConfidence ?? 0) >= 0.55,
              !voice.outgoing.contains(where: { $0.end > (handoff - 4) * voice.beat
                && $0.start < handoff * voice.beat }),
              SoloTouchPlanner.roll(identity: incoming.url?.path ?? incoming.title,
                                    beat: Int(handoff), seed: seed) < (mode == .subtle ? 0.40 : 1) else { return nil }
        return Self(kind: .rhythmCut, startBeat: handoff - (mode == .subtle ? 2 : 4), endBeat: handoff,
            totalBeats: total, mode: mode)
    }

    private func smooth(_ value: Double, _ start: Double, _ end: Double) -> Double {
        let p = min(max((value - start) / max(end - start, 0.00001), 0), 1)
        return p * p * (3 - 2 * p)
    }
}
