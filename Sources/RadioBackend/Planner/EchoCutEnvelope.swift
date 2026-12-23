// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// A shaped introduction, a one-bar bass exchange, then a source cut with
/// one bar of echo decay. The approach is audible, not silent pre-roll.
enum EchoCutEnvelope {
    typealias Plan = TransitionEnvelope.TransitionPlan

    static let preferredBars = 16

    /// Ordinary placements must leave fifteen approach bars without moving
    /// the chosen landing or borrowing audio before either planned start.
    static func supportsNormalApproach(bars: Int, handoff: Double) -> Bool {
        Double(bars) * handoff >= Double(preferredBars - 1)
    }

    /// Preserve the exact pair of musical landing points selected by the
    /// planner. Remove surplus pre-roll and the old 4–16 bar post-cut fade.
    static func compact(_ plan: Plan, outgoingBPM: Double, incomingBPM: Double) -> Plan {
        if plan.style == .backspin {
            return Backspin.compact(plan, outgoingBPM: outgoingBPM, incomingBPM: incomingBPM)
        }
        guard plan.style == .echoCut, !plan.isEmergency,
              outgoingBPM > 0, incomingBPM > 0 else { return plan }
        let approachBars = min(preferredBars - 1, max(Int((Double(plan.bars) * plan.bassHandoff).rounded(.down)), 1))
        let removedBars = Double(plan.bars) * plan.bassHandoff - Double(approachBars)
        var result = Plan(bars: approachBars + 1, style: .echoCut,
            startTime: plan.startTime + removedBars * 240 / outgoingBPM,
            incomingEntryTime: plan.incomingEntryTime + removedBars * 240 / incomingBPM,
            bassHandoff: Double(approachBars) / Double(approachBars + 1),
            vocalMode: .avoidOverlap, tempoTargetPercent: plan.tempoTargetPercent,
            heatLift: plan.heatLift, performance: plan.performance,
            outgoingBoundaryKind: plan.outgoingBoundaryKind, incomingBoundaryKind: plan.incomingBoundaryKind)
        result.isSelectedEchoExit = plan.isSelectedEchoExit
        result.musicalPlacement = plan.musicalPlacement
        result.placementScore = plan.placementScore
        return result
    }

    static func frame(progress: Double, plan: Plan,
                      source: TransitionEnvelope.DeckControls) -> TransitionAutomationKeyframe {
        let p = min(max(progress, 0), 1), cut = plan.bassHandoff
        let bar = 1 / Double(max(plan.bars, 1)), beat = bar / 4
        func ease(_ start: Double, _ end: Double) -> Float {
            let x = min(max((p - start) / max(end - start, 1e-6), 0), 1)
            return Float(x * x * (3 - 2 * x))
        }
        func band(_ from: Float, _ to: Float, _ amount: Float) -> Float {
            MagicMixAutomationMath.amplitudeBlendDB(from, to, amount: Double(amount))
        }
        // Scale the approach for late, explicitly selected echo exits too.
        // Texture hints early; the body and fader arrive across the approach,
        // not in the final beat. Keep bass out until the last bar.
        let hintEnd = min(3 * bar, cut * 0.30)
        let bodyStart = min(4 * bar, cut * 0.30)
        let takeoverStart = max(cut - 3 * bar, cut * 0.65)
        let arrival = 0.40 * ease(0, hintEnd)
            + 0.35 * ease(hintEnd, takeoverStart)
            + 0.25 * ease(takeoverStart, cut)
        let high = band(-12, -3, ease(0, cut * 0.60))
        // Cut plans do not currently carry the live vocal/stem arrangement.
        // Keep their incoming body conservative rather than assuming silence.
        let protectVoice = plan.vocalMode != .instrumental
        let mid = band(protectVoice ? -18 : -12, protectVoice ? -10 : -5,
                       ease(bodyStart, takeoverStart))
        let bass = MagicMixAutomationMath.bandExchange(progress: p,
            start: max(cut - bar, 0), end: cut, outgoingStart: source.low,
            floorDB: ChannelEQLaw.minimumDB)
        let space = ease(bodyStart, cut)
        // Feed the echo during the final two beats, while the outgoing gain
        // remains at programme level. Stopping the source does not stop its FX
        // return. Only clean up that return in the last beat of its decay bar.
        let tailEnd = min(cut + 4 * beat, 1)
        let cleanup = 1 - ease(max(cut, tailEnd - beat), tailEnd)
        let echo = 0.45 * ease(cut - 2 * beat, cut) * cleanup
        let out = DeckAutomationFrame(gain: source.gain * cleanup,
            lowEQ: bass.outgoingLow,
            midEQ: band(source.mid, min(source.mid, -3), space),
            highEQ: band(source.high, min(source.high, -3.5), space),
            filter: source.filter, lowIsolator: source.lowIsolator,
            echoMix: echo, delayMix: 0, reverbMix: 0, flangerMix: 0, distortionMix: 0)
        let incoming = DeckAutomationFrame(gain: plan.performance.incomingTargetGain * arrival,
            lowEQ: bass.incomingLow,
            midEQ: band(mid, 0, ease(takeoverStart, cut)),
            highEQ: band(high, 0, ease(cut * 0.60, cut)),
            filter: 0.24 * (1 - ease(0, takeoverStart)), lowIsolator: 0,
            echoMix: 0, delayMix: 0, reverbMix: 0, flangerMix: 0, distortionMix: 0)
        return .init(progress: p, outgoing: out, incoming: incoming)
    }
}
