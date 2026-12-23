// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Accelerate
import AVFoundation
import Foundation

/// Compact source-time vocal prominence, not a calibrated probability of speech.
/// Kept with analysis metadata independently of the evictable separated audio.
struct StemVocalEvidence: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let sampleRate = 4.0
    var version = currentVersion
    let duration: Double
    let levels: Data
    let regions: [VocalWaveformRegion]

    var isValid: Bool {
        version == Self.currentVersion && duration.isFinite && duration > 0 && duration <= 7_200
            && levels.count == Int(ceil(duration * Self.sampleRate))
            && VocalWaveformRegion.isValidTimeline(regions)
            && regions.allSatisfy { $0.end <= duration }
    }
    func value(at time: Double) -> Double {
        guard time.isFinite, time >= 0, time < duration else { return 0 }
        let index = Int(time * Self.sampleRate)
        return levels.indices.contains(index) ? Double(levels[index]) / 255 : 0
    }
}
