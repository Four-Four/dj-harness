// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import AVFoundation
import Foundation

/// A short, decelerating two-beat reverse, rendered before the countdown. No
/// negative AU rates, feedback loops, new graph connections or stored effects.
enum Backspin {
    static let durationBeats = 2.0

    static func compact(_ plan: TransitionEnvelope.TransitionPlan, outgoingBPM: Double,
                        incomingBPM: Double) -> TransitionEnvelope.TransitionPlan {
        guard plan.style == .backspin, !plan.isEmergency, outgoingBPM > 0, incomingBPM > 0 else { return plan }
        let approach = min(7, max(Int((Double(plan.bars) * plan.bassHandoff).rounded(.down)), 1))
        let removed = Double(plan.bars) * plan.bassHandoff - Double(approach)
        return .init(bars: approach + 1, style: .backspin,
            startTime: plan.startTime + removed * 240 / outgoingBPM,
            incomingEntryTime: plan.incomingEntryTime + removed * 240 / incomingBPM,
            bassHandoff: Double(approach) / Double(approach + 1), vocalMode: .avoidOverlap,
            tempoTargetPercent: plan.tempoTargetPercent, heatLift: plan.heatLift, performance: plan.performance,
            outgoingBoundaryKind: plan.outgoingBoundaryKind, incomingBoundaryKind: plan.incomingBoundaryKind)
    }

    static func frame(progress: Double, plan: TransitionEnvelope.TransitionPlan,
                      source: TransitionEnvelope.DeckControls) -> TransitionAutomationKeyframe {
        let beat = durationBeats / Double(max(plan.bars * 4, 1))
        let p = min(max((progress - plan.bassHandoff + beat) / beat, 0), 1)
        // Let the reverse speak before the incoming takes over.
        let fade = min(max((p - 0.20) / 0.80, 0), 1)
        let angle = fade * fade * (3 - 2 * fade) * .pi / 2
        let out = DeckAutomationFrame(gain: p >= 1 ? 0 : source.gain * Float(cos(angle)),
            lowEQ: source.low, midEQ: source.mid, highEQ: source.high,
            filter: source.filter, lowIsolator: source.lowIsolator,
            echoMix: 0, delayMix: 0, reverbMix: 0, flangerMix: 0, distortionMix: 0)
        let incoming = DeckAutomationFrame(gain: plan.performance.incomingTargetGain * Float(sin(angle)),
            lowEQ: 0, midEQ: 0, highEQ: 0, filter: 0, lowIsolator: 0,
            echoMix: 0, delayMix: 0, reverbMix: 0, flangerMix: 0, distortionMix: 0)
        return .init(progress: progress, outgoing: out, incoming: incoming)
    }
}
