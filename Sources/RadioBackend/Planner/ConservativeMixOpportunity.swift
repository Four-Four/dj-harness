// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Placement preferences only: never changes a performed envelope, loosens an
/// audition gate, or infers that two dense drum patterns must clash. The local
/// descriptors are a risk prior; rendered bass exposure is stronger evidence.
enum ConservativeMixOpportunity {
    static func rhythmicPressure(_ slice: MagicMixAuditionSlice) -> Double {
        func unit(_ x: Double) -> Double { x.isFinite ? min(max(x, 0), 1) : 0.5 }
        return unit(slice.rhythmicDensity) * sqrt(unit(slice.energy))
            * (0.65 + 0.35 * unit(slice.bassWeight))
    }

    static func overlapPenalty(pairedPressure: Double, bars: Int) -> Double {
        guard pairedPressure.isFinite, bars > 0 else { return 0 }
        return min(max(pairedPressure, 0), 1) * 0.14 * min(0.5 + Double(bars) / 128, 1)
    }
}

extension MixPlanner {
    /// Bounded local sampling keeps the candidate search cheap. Measured
    /// breakdowns can win inside a record; an outro label is not enough.
    func conservativeOverlapPenalty(outgoing: MixPlanningDeck, incoming: MixPlanningDeck,
        start: Double, entry: Double, bars: Int, incomingRate: Double) -> Double {
        guard bestChoice, conservativeChoice, !activeEmergencyMode,
              let source = outgoing.audioIntelligence, source.isCurrent,
              let destination = incoming.audioIntelligence, destination.isCurrent,
              let bpm = outgoing.bpm, bpm > 0, incomingRate > 0 else { return 0 }
        let duration = Double(bars) * 240 / bpm
        var pressure = 0.0
        for index in 0..<8 {
            let elapsed = duration * (Double(index) + 0.5) / 8
            let a = auditionSlice(source, at: start + elapsed)
            let b = auditionSlice(destination, at: entry + elapsed * incomingRate)
            pressure += ConservativeMixOpportunity.rhythmicPressure(a) * ConservativeMixOpportunity.rhythmicPressure(b)
        }
        return ConservativeMixOpportunity.overlapPenalty(pairedPressure: pressure / 8, bars: bars)
    }
}
