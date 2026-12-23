// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// How Auto Mix moves the two channel LOW knobs through one transition.
///
/// Bass management is the heart of DJing, so this is written the way a DJ
/// would describe it, in knob positions on a DJM-V10 in EQ mode
/// (`ChannelEQLaw`), and the automation turns the knobs the way a hand does:
/// steadily in rotation, never jumping to a value no hand could reach.
///
/// The rule every shape obeys: **one dominant low end at a time.** Outside
/// the swap window the quieter LOW sits at the whisper (7 o'clock) while the
/// louder is near unity; inside the window the two knobs cross, briefly, on
/// the way to the handoff downbeat. Two basslines at comparable level for
/// bars on end is the beginner's mistake and this type cannot produce it.
///
/// The positions:
/// - **Whisper**, 7 o'clock (−26 dB). Where the incoming LOW waits through
///   the layer-in, and where the outgoing LOW finishes. On a large PA a
///   −26 dB shelf is felt rather than heard, which is why the room does not
///   gap when a record's bass is "off".
/// - **Rest**, 8 o'clock (about −23 dB). Where the outgoing LOW stops at the
///   moment of the swap. The last step to the whisper comes with its fader.
/// - **Unity**, 12 o'clock. Where the incoming LOW lands on the downbeat.
struct LowEndPlan: Equatable, Sendable {
    /// The four shapes a transition's low end can take.
    enum Shape: String, Sendable {
        /// The everyday exchange: outgoing 12 → 8 while incoming 7 → 12 over
        /// `swapBeats`, landing on the handoff downbeat.
        case swap
        /// An energy device: the outgoing LOW goes to the whisper first, the
        /// room has `breathBeats` with no bass, then the incoming LOW lands
        /// on the one. Used when the set is heating or a drop is arriving.
        case breath
        /// The outgoing's own arrangement removes its bass at the handoff (a
        /// breakdown). Nothing to trade: the incoming LOW comes in over the
        /// last beat and the outgoing LOW is left alone until its fader goes.
        case breakdownEntry
        /// Bass Swap / Drop Switch into a labelled drop: the tight 0.75-bar
        /// impact exchange with the incoming boost (`dropImpactFrame`).
        case dropImpact
    }

    var shape: Shape
    /// Beats the exchange takes, ending on the handoff downbeat. Instant
    /// gestures use a quarter beat so the move is still a ramp, not a click.
    var swapBeats: Double
    /// Beats of no bass before the downbeat. Only the `.breath` shape uses it.
    var breathBeats: Double
    /// The whisper position, as decibels on `ChannelEQLaw`.
    var whisperDB: Float = ChannelEQLaw.decibels(clockHours: 7)
    /// The outgoing's rest position after the swap.
    var restDB: Float = ChannelEQLaw.decibels(clockHours: 8)

    /// The exchange width in bars, for readers that think in bars (the
    /// stem-assist drum release, the audition repair tuner).
    var swapBars: Double { swapBeats / 4 }

    /// A blend's everyday swap.
    static func swap(beats: Double) -> LowEndPlan {
        LowEndPlan(shape: .swap, swapBeats: beats, breathBeats: 0)
    }

    /// An instant gesture (Bass Swap outside a drop, Filter Dissolve, the
    /// echo and loop exits): a quarter beat so it is a decisive move rather
    /// than a digital step.
    static let gesture = LowEndPlan(shape: .swap, swapBeats: 0.25, breathBeats: 0)
    static let dropImpact = LowEndPlan(shape: .dropImpact, swapBeats: 3, breathBeats: 0)
}

/// Produces the two LOW knob positions at a moment of the transition.
enum LowEndChoreography {
    struct Frame: Equatable, Sendable {
        /// Channel LOW EQ of the outgoing deck, dB on `ChannelEQLaw`.
        let outgoingLowDB: Float
        /// Channel LOW EQ of the incoming deck, dB on `ChannelEQLaw`.
        let incomingLowDB: Float
    }

    /// Everything the shapes need from the rest of the envelope.
    struct Context: Equatable, Sendable {
        /// Transition progress 0…1.
        let progress: Double
        /// The handoff downbeat as progress.
        let handoff: Double
        /// One bar as a fraction of the transition.
        let barFraction: Double
        /// Where the DJ left the outgoing LOW knob before the mix. The
        /// automation moves it down from here and never above it.
        let outgoingSourceLowDB: Float
        /// The outgoing's exit release window (`transitionExitWindow`), over
        /// which its LOW goes from rest to whisper as its fader leaves.
        let exitReleaseStart: Double
        let exitEnd: Double

        var beatFraction: Double { barFraction / 4 }
    }

    static func frame(_ plan: LowEndPlan, context c: Context) -> Frame {
        let whisper = ChannelEQLaw.clamp(plan.whisperDB)
        let rest = ChannelEQLaw.clamp(plan.restDB)
        let outgoingStart = min(ChannelEQLaw.clamp(c.outgoingSourceLowDB), ChannelEQLaw.maximumDB)
        switch plan.shape {
        case .swap:
            let swapWidth = max(plan.swapBeats, 0.25) * c.beatFraction
            let swapStart = max(c.handoff - swapWidth, 0)
            let swap = ramp(c.progress, from: swapStart, to: c.handoff)
            // The outgoing turns down to rest through the window, then from
            // rest to the whisper while its fader leaves. `min` keeps a LOW
            // the DJ had already cut below rest where it is.
            let outgoingAfterSwap = min(outgoingStart, rest)
            let outgoingLow = c.progress < c.handoff
                ? turn(from: outgoingStart, to: outgoingAfterSwap, amount: swap)
                : turn(from: outgoingAfterSwap, to: min(outgoingAfterSwap, whisper),
                       amount: ramp(c.progress, from: c.exitReleaseStart, to: c.exitEnd))
            let incomingLow = turn(from: whisper, to: 0, amount: swap)
            return Frame(outgoingLowDB: outgoingLow, incomingLowDB: incomingLow)

        case .breath:
            // Bass out first: the outgoing LOW reaches the whisper
            // before a measured gap. The incoming then rises over a separate
            // one-to-four-beat move and lands on the downbeat. `swapBeats`
            // describes the outgoing turn; its half-width describes the
            // incoming turn, so longer transition types do not collapse into
            // the same last-half-beat bass switch.
            let separation = max(plan.breathBeats, 0.5) * c.beatFraction
            let incomingRise = min(max(plan.swapBeats * 0.5, 1), 4) * c.beatFraction
            let incomingStart = max(c.handoff - incomingRise, 0)
            let outgoingEnd = max(incomingStart - separation, 0)
            let outgoingStartAt = max(outgoingEnd - max(plan.swapBeats, 0.25) * c.beatFraction, 0)
            let outgoingLow = turn(from: outgoingStart, to: min(outgoingStart, whisper),
                                   amount: ramp(c.progress, from: outgoingStartAt, to: outgoingEnd))
            let landing = ramp(c.progress, from: max(incomingStart, outgoingEnd), to: c.handoff)
            let incomingLow = turn(from: whisper, to: 0, amount: landing)
            return Frame(outgoingLowDB: outgoingLow, incomingLowDB: incomingLow)

        case .breakdownEntry:
            // The record's own breakdown has taken the bass out; the knob is
            // left where the DJ had it until the fader leaves, then goes to
            // the whisper with it. The incoming LOW enters over the last beat.
            let outgoingLow = turn(from: outgoingStart, to: min(outgoingStart, whisper),
                                   amount: ramp(c.progress, from: c.exitReleaseStart, to: c.exitEnd))
            let incomingLow = turn(from: whisper, to: 0,
                                   amount: ramp(c.progress, from: max(c.handoff - c.beatFraction, 0), to: c.handoff))
            return Frame(outgoingLowDB: outgoingLow, incomingLowDB: incomingLow)

        case .dropImpact:
            // Handled by `MagicMixAutomationMath.dropImpactFrame`, which also
            // shapes gain and the upper bands; the caller maps its low values
            // onto the knob range. Reported here only so every shape has a
            // defined frame.
            return Frame(outgoingLowDB: outgoingStart, incomingLowDB: whisper)
        }
    }

    /// Turns a knob from one position to another the way a hand does: linear
    /// in rotation on the desk's law, which is neither linear in decibels
    /// nor in amplitude. `amount` is 0…1.
    static func turn(from startDB: Float, to endDB: Float, amount: Double) -> Float {
        let a = ChannelEQLaw.rotation(forDecibels: startDB)
        let b = ChannelEQLaw.rotation(forDecibels: endDB)
        let t = amount.isFinite ? min(max(amount, 0), 1) : 0
        return ChannelEQLaw.decibels(rotation: a + (b - a) * t)
    }

    /// 0 before `from`, 1 after `to`, linear between. A zero-length window
    /// is a step at `from`.
    static func ramp(_ progress: Double, from start: Double, to end: Double) -> Double {
        guard end > start else { return progress >= start ? 1 : 0 }
        return min(max((progress - start) / (end - start), 0), 1)
    }
}
