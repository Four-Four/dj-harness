// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Acceptance gates, not musical ranking weights. Descriptor estimates and
/// rendered PCM have different units: keep their calibrated limits explicit.
/// A repairable PCM result is permission to render ONE correction, not to play.
enum MixAcceptancePolicy {
    enum Descriptor {
        static let score = 0.50
        static let energy = 0.58
        static let bass = 0.48
        static let peakLoad = 1.72
        static let vocalCollision = 0.74
    }

    static let structuralPlacementScore = 0.50
    static let automaticTechnoPlacementScore = 0.61
    static let maximumStructuralVocalConflict = 0.68 // strict upper bound
    static let reliableGridConfidence = 0.52
    static let maximumGridDriftSeconds = 0.120

    static func accepts(_ result: MagicMixAuditionResult) -> Bool {
        result.score >= Descriptor.score
            && result.minimumEnergyRatio >= Descriptor.energy
            && result.minimumBassRatio >= Descriptor.bass
            && result.peakLoadRatio <= Descriptor.peakLoad
            && result.peakVocalCollision <= Descriptor.vocalCollision
    }

    static func rejectsGrid(_ fit: BeatGridTransitionFit?) -> Bool {
        guard let fit else { return false }
        return fit.confidence >= reliableGridConfidence && abs(fit.driftSeconds) > maximumGridDriftSeconds
    }
}
