// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Confidence in a tempo interpretation, distinct from confidence in its beat
/// phase. Neighbouring bins on one wide peak are not competing tempo families.
enum TempoFamilyConfidence {
    static func evaluate(winningLag: Double, rate: Double, correlations: [Int: Double], hint: Double?) -> Double {
        guard winningLag.isFinite, winningLag > 0, rate.isFinite, rate > 0 else { return 0.05 }
        let nearest = Int(winningLag.rounded())
        let strength = min(max(correlations[nearest] ?? 0, 0), 1)
        let radius = max(2, winningLag * 0.06)
        let rival = correlations.filter { abs(Double($0.key) - winningLag) > radius }
            .max { $0.value < $1.value }
        let rivalStrength = min(max(rival?.value ?? 0, 0), 1)
        let margin = min(max((strength - rivalStrength) / max(strength * 0.45, 0.01), 0), 1)
        var confidence = strength * (0.45 + 0.50 * margin)
        // A corroborating tag may resolve an otherwise ambiguous half/double
        // interpretation a little. It cannot make weak audio strong, or reward
        // a winning family that contradicts the tag.
        if let hint, hint.isFinite, hint > 0,
           abs(rate * 60 / winningLag / hint - 1) < 0.03,
           let rival, abs(rate * 60 / Double(rival.key) / hint - 1) > 0.08 {
            confidence += strength * 0.12 * (1 - margin)
        }
        return min(max(confidence, 0.05), 0.99)
    }
}
