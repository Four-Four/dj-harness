// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// The channel EQ knob of a Pioneer DJM-V10 / DJM-A9 in **EQ mode**.
///
/// four-four's mixer is modelled on that desk so that a DJ's instincts about
/// knob positions ("take the outgoing low down to 8 o'clock", "leave the
/// incoming low at 7") carry over exactly, and so that Auto Mix's low-end
/// choreography is expressed in the same positions a hand would use.
///
/// What is published (DJM-V10 and DJM-A9 operating instructions,
/// "Channel equalizer characteristic"):
/// - Every band spans **−26 dB to +6 dB** in EQ mode, 0 dB at 12 o'clock.
///   (Isolator mode, which reaches −∞, is not modelled: the owner mixes in
///   EQ mode, and a −26 dB shelf is what keeps a room from "gapping" on a
///   large PA when the low is taken off.)
/// - The LOW band is referenced at **200 Hz** on the V10; the mid/low split
///   in `DJAudioEngine.configureEQ` follows it.
/// - The knob turns 150° either side of centre: 7 o'clock is the cut stop,
///   12 is unity, 5 o'clock is the boost stop.
///
/// What is **not** published: the taper, i.e. decibels per degree. Pioneer's
/// own description of EQ mode is that the early rotation cuts faster than
/// isolator mode and the end of travel stops at −26 dB. Until the owner's
/// mixer is measured (a 60 Hz tone through one channel, master recorded,
/// LOW stepped through 11, 10, 9, 8, 7:30 and the stop), the cut side uses a
/// front-loaded power law chosen to land on these provisional positions:
///
/// | o'clock | 11 | 10 | 9 | 8 | 7 |
/// |---|---|---|---|---|---|
/// | dB | −7 | −13 | −19 | −23 | −26 |
///
/// `provisionalCutExponent` is the single number to refit from a measurement.
/// The boost side is linear to +6 dB; nothing in Auto Mix uses it.
enum ChannelEQLaw {
    /// The cut stop, 7 o'clock, in EQ mode.
    static let minimumDB: Float = -26
    /// The boost stop, 5 o'clock.
    static let maximumDB: Float = 6

    /// Shape of the cut side: dB(t) = minimumDB × (1 − (1 − t)^exponent) for
    /// t = fraction of travel from 12 toward 7. Values above 1 front-load the
    /// cut (early rotation does more), which is how Pioneer describes EQ mode.
    /// Refit this from a measurement of the real desk.
    static let provisionalCutExponent: Double = 1.4

    // MARK: Rotation ↔ decibels

    /// Rotation from centre as a signed fraction: −1 at 7 o'clock, 0 at 12,
    /// +1 at 5 o'clock.
    static func decibels(rotation: Double) -> Float {
        let t = rotation.isFinite ? min(max(rotation, -1), 1) : 0
        if t < 0 {
            let cut = 1 - pow(1 + t, provisionalCutExponent)
            return minimumDB * Float(cut)
        }
        return maximumDB * Float(t)
    }

    static func rotation(forDecibels dB: Float) -> Double {
        let value = dB.isFinite ? min(max(dB, minimumDB), maximumDB) : 0
        if value < 0 {
            let cut = Double(value / minimumDB)               // 0…1
            return pow(1 - cut, 1 / provisionalCutExponent) - 1
        }
        return Double(value / maximumDB)
    }

    // MARK: Clock positions

    /// Decibels at a clock-face position, 7…17 (5 o'clock is 17). Fractions
    /// are allowed: 7.5 is half past seven.
    static func decibels(clockHours: Double) -> Float {
        decibels(rotation: rotation(clockHours: clockHours))
    }

    /// 12 o'clock is 0; each hour is 30° so 5 hours cover the 150° per side.
    static func rotation(clockHours: Double) -> Double {
        let hours = clockHours.isFinite ? min(max(clockHours, 7), 17) : 12
        return (hours - 12) / 5
    }

    /// Clamps any requested channel EQ gain into the desk's range.
    static func clamp(_ dB: Float) -> Float {
        dB.isFinite ? min(max(dB, minimumDB), maximumDB) : 0
    }
}
