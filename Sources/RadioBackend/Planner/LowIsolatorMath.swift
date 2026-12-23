// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Shared asymmetric transfer law for the RMX-style low isolator. Keeping the
/// inverse beside the DSP mapping lets Magic Mix perform decibel-domain bass
/// curves while the physical/UI control remains a conventional -1...1 knob.
enum LowIsolatorMath {
    nonisolated static func gainDB(for controlValue: Float) -> Float {
        let value = min(max(controlValue, -1), 1)
        return value < 0
            ? -96 * pow(-value, 1.35)
            : 6 * pow(value, 1.20)
    }

    nonisolated static func controlValue(forGainDB gainDB: Float) -> Float {
        if gainDB < 0 {
            return -pow(min(max(-gainDB / 96, 0), 1), 1 / 1.35)
        }
        return pow(min(max(gainDB / 6, 0), 1), 1 / 1.20)
    }
}
