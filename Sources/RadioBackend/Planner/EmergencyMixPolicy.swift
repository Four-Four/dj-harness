// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Continuity fallback, deliberately independent of phrase labels, Heat/Cool,
/// learned preferences and the normal shortlist's arrangement vetoes.
enum EmergencyMixPolicy {

    /// Where the outgoing fader is fully closed: three quarters of the mix.
    static let faderCloses = 0.75
    /// Where the two LOW knobs swap: the crossfade's equal-power midpoint,
    /// both faders at −3 dB. Swapping later, where the outgoing fader is
    /// already closing, would leave the room without bass for the last bars
    /// of the crossfade; swapping here keeps one bass at no worse than −3 dB.
    static let lowSwap = 0.375

    /// A short, equal-power handover with no stacked mid/high EQ, isolator
    /// cuts or effects. The two channel LOW knobs still make the same
    /// half-bar swap a planned blend makes (`LowEndChoreography`, build 330):
    /// the incoming LOW waits at the 7 o'clock whisper and lands at unity at
    /// `lowSwap`; the outgoing LOW rests at 8 o'clock and reaches the whisper
    /// as its fader closes. Two full basses through an equal-power crossfade
    /// is the one thing an emergency mix must not do either. The incoming is
    /// otherwise neutral and fully up for the final quarter; ending transport
    /// cannot reveal a hidden level change.
    static func frame(progress: Double, source: TransitionEnvelope.DeckControls, incomingGain: Float,
                      bars: Int = 4, lowEnd: LowEndPlan = .swap(beats: 2)) -> TransitionAutomationKeyframe {
        let p = min(max(progress, 0), 1)
        let x = min(p / faderCloses, 1)
        let eased = x * x * (3 - 2 * x)
        let theta = eased * .pi / 2
        let outGain = p >= faderCloses ? Float(0) : source.gain * Float(cos(theta))
        let inGain = incomingGain * Float(sin(theta))
        let low = LowEndChoreography.frame(lowEnd, context: .init(
            progress: p, handoff: lowSwap, barFraction: 1 / Double(max(bars, 1)), outgoingSourceLowDB: source.low,
            exitReleaseStart: lowSwap, exitEnd: faderCloses))
        func neutral(_ gain: Float, lowEQ: Float) -> DeckAutomationFrame {
            DeckAutomationFrame(gain: gain, lowEQ: lowEQ, midEQ: 0, highEQ: 0, filter: 0, lowIsolator: 0,
                echoMix: 0, delayMix: 0, reverbMix: 0, flangerMix: 0, distortionMix: 0)
        }
        var outgoing = neutral(outGain, lowEQ: low.outgoingLowDB)
        outgoing.midEQ = source.mid; outgoing.highEQ = source.high
        outgoing.filter = source.filter; outgoing.lowIsolator = source.lowIsolator
        return TransitionAutomationKeyframe(progress: p, outgoing: outgoing, incoming: neutral(inGain, lowEQ: low.incomingLowDB))
    }
}
