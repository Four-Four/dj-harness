// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Ordinary Heat prefers a measured step, not the largest available jump.
/// Values are changes in analyzed heat (0...1), not gain, BPM or loudness dB.
/// This shapes ranking only: a larger jump remains available as a safe fallback.
enum HeatSelectionPolicy {
    static let regularTargetLift = 0.06
    static let regularStrength = 0.80

    static func rankedLift(_ lift: Double, intent: MagicMixEnergy) -> Double {
        guard intent == .heat, lift > regularTargetLift else { return lift }
        return regularTargetLift - (lift - regularTargetLift) * 0.35
    }

    /// Preserve each placement evidence profile's allowance near zero while
    /// giving the best direction score to a modest, positive lift. Overshoot
    /// falls away gently; it is not a new acceptance threshold.
    static func regularDirectionFit(lift: Double, allowance: Double) -> Double {
        let rise = min(max((lift + allowance) / (regularTargetLift + allowance), 0), 1)
        return rise * exp(-max(lift - regularTargetLift, 0) / 0.25)
    }
}
