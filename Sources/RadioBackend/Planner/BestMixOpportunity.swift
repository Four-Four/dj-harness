// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Best has no playtime target. Waiting beyond an earlier usable opportunity
/// still needs a musical benefit; this bounded preference never rejects audio.
enum BestMixOpportunity {
    /// A preference for letting a newly arrived record establish itself, not
    /// another target duration. A stronger musical exit can still win sooner.
    static func shortSoloPenalty(seconds: Double, bpm: Double) -> Double {
        guard seconds.isFinite, bpm.isFinite, bpm > 0 else { return 0 }
        let phrase = 128 * 60 / bpm
        return min(max((phrase - seconds) / phrase, 0), 1) * 0.08
    }
    static func waitingCost(start: Double, earliest: Double, rate: Double, bpm: Double,
                            conservative: Bool = false) -> Double {
        guard start.isFinite, earliest.isFinite, rate.isFinite, rate > 0,
              bpm.isFinite, bpm > 0 else { return 0 }
        let additionalSeconds = max(start - earliest, 0) / rate
        let phraseAllowance = min(max(64 * 60 / (bpm * rate), 16), 45)
        // Conservative gives a cleaner later passage more room to win, without
        // making a distant outro free merely because it is quiet.
        return min(max(additionalSeconds - phraseAllowance, 0) / 60 * 0.025, 0.12) * (conservative ? 0.3 : 1)
    }
}
