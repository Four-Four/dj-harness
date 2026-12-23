// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// A user-requested retry widens musical preferences, not audio safety or the
/// selected playlist/genre. Failed batches can widen without forcing emergency.
struct AutoMixSearchPolicy: Equatable, Sendable {
    private(set) var retry: Int = 0
    var entrySearchFraction: Double { [0.45, 0.60, 0.70, 0.80][retry] }

    /// Account for *both* tracks and the incoming solo runway before choosing
    /// a length. Previously a rejected 64-bar choice masked a valid 32/16-bar mix.
    static func fallbackBars(
        choices: [Int], earliest: TimeInterval, outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval, incomingDownbeat: TimeInterval,
        beat: TimeInterval, incomingRate: Double, postMixRunway: TimeInterval,
        latestCompletion: TimeInterval?
    ) -> Int? {
        guard beat.isFinite, beat > 0, incomingRate.isFinite, incomingRate > 0 else { return nil }
        return choices.first { bars in
            let duration = Double(bars * 4) * beat
            return earliest + duration <= outgoingDuration
                && max(incomingDownbeat, 0) + duration * incomingRate + postMixRunway <= incomingDuration
                && (latestCompletion.map { earliest + duration <= $0 } ?? true)
        }
    }
}
