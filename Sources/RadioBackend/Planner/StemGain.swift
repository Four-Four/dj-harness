// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Shared vocal levels for the auditioned and legacy transition paths.
enum VocalStemFade {
    static let floor: Float = 0.30

    static func interpolate(from: Float, to: Float, progress: Double) -> Float {
        let x = Float(min(max(progress.isFinite ? progress : 0, 0), 1))
        return from + (to - from) * x * x * (3 - 2 * x)
    }

    static func gains(progress: Double, transfer: Double, fade: Double) -> (outgoing: Float, incoming: Float) {
        guard fade.isFinite, fade > 0, transfer.isFinite else { return (1, 1) }
        return (interpolate(from: 1, to: floor, progress: (progress - transfer + fade) / fade),
                interpolate(from: floor, to: 1, progress: (progress - transfer) / fade))
    }
}
