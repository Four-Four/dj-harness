// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Beat confidence is not downbeat confidence. Do not turn an unidentifiable
/// beat-one position (often a uniform groove) into a confident drop/cut cue.
/// Weak meter does NOT disqualify a record or turn off its tempo/beat lock.
enum MeterMixPolicy {
    static func hasReliableMeter(_ grid: BeatGridMap?) -> Bool {
        guard let grid, grid.isUsable, let confidence = grid.downbeatConfidence else { return false }
        return confidence >= 0.35
    }

    static func allowsAutoStyle(_ style: MagicMixStyle, outgoing: BeatGridMap?, incoming: BeatGridMap?) -> Bool {
        guard style != .backspin else { return false }
        if hasReliableMeter(outgoing) && hasReliableMeter(incoming) { return true }
        switch style {
        case .dropSwitch, .brake, .backspin, .echoCut, .mosaic, .bassSwap: return false
        case .layeredBlend, .invisibleBlend, .technoLayer, .filterDissolve, .echoOut, .loopOut: return true
        }
    }
}
