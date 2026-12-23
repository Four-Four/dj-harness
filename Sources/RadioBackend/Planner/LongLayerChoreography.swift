// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Sustained Layer/Techno/Invisible entrances trade texture, body and bass at
/// different times. Values feed the shared envelope/audibility budget, never
/// a live-only override. Short blends and the other styles keep their scores.
enum LongLayerChoreography {
    static func applies(to plan: TransitionEnvelope.TransitionPlan) -> Bool {
        plan.bars >= 64 && plan.bassHandoff >= 0.5
            && (plan.style == .layeredBlend || plan.style == .technoLayer || plan.style == .invisibleBlend)
    }

    struct Bands {
        let incomingHigh: Float
        let incomingMid: Float
        let outgoingHigh: Float
        let outgoingMid: Float
    }

    static func bands(progress: Double, plan: TransitionEnvelope.TransitionPlan,
                      source: TransitionEnvelope.DeckControls, layerStart: Double,
                      exitEnd: Double) -> Bands {
        let bar = 1 / Double(plan.bars), handoff = plan.bassHandoff
        let invisible = plan.style == .invisibleBlend
        let layered = plan.style == .layeredBlend
        let highKnee = max(layerStart + 4 * bar,
            min(layerStart + (invisible ? 16 : layered ? 8 : 12) * bar, handoff - 16 * bar))
        let highEnd = max(highKnee + 4 * bar, layered
            ? min(layerStart + 16 * bar, handoff - 8 * bar)
            : handoff - (invisible ? 6 : 8) * bar)
        let bodyStart = min(layerStart + 8 * bar, handoff - 12 * bar)
        // The incoming high shelf opens before its body. No boosts: the
        // existing spectral budget compresses these cuts and protects vocals.
        let incomingHigh = MagicMixAutomationMath.finessedBandValue(progress: progress,
            start: layerStart, knee: highKnee, end: highEnd,
            startDB: invisible ? -10 : -8, kneeDB: invisible ? -4 : layered ? -2.5 : -3, endDB: 0)
        let incomingMid = MagicMixAutomationMath.finessedBandValue(progress: progress,
            start: bodyStart, knee: max(bodyStart + 4 * bar, handoff - 12 * bar), end: handoff,
            startDB: invisible ? -16 : -14, kneeDB: -5, endDB: 0)
        // First make shallow room for the new hats; move the old body later.
        // A quiet tail still needs spectrum: don't compound a falling fader
        // with the former 5–7 dB cut on both upper bands.
        let tailFloor = max(plan.performance.outgoingSpectralFloor, -3.5)
        let outgoingHigh = MagicMixAutomationMath.finessedBandValue(progress: progress,
            start: layerStart + 8 * bar, knee: handoff - 8 * bar,
            end: min(handoff + 8 * bar, exitEnd),
            startDB: source.high, kneeDB: min(source.high, -2.25), endDB: min(source.high, tailFloor))
        let outgoingMid = MagicMixAutomationMath.finessedBandValue(progress: progress,
            start: max(layerStart + 12 * bar, handoff - 10 * bar),
            knee: min(handoff + 4 * bar, exitEnd - 2 * bar), end: exitEnd,
            startDB: source.mid, kneeDB: min(source.mid, -1.25), endDB: min(source.mid, tailFloor))
        return Bands(incomingHigh: incomingHigh, incomingMid: incomingMid,
                     outgoingHigh: outgoingHigh, outgoingMid: outgoingMid)
    }
}
