// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

struct VocalWaveformRegion: Codable, Equatable, Sendable {
    let start: Double
    let end: Double
    var strength: Float? = nil

    static func isValidTimeline(_ regions: [Self]) -> Bool {
        guard regions.count <= 14_400 else { return false }
        var previousEnd = 0.0
        for region in regions {
            guard region.start.isFinite, region.end.isFinite,
                  region.start >= previousEnd, region.end > region.start,
                  region.end <= 7_200,
                  region.strength.map({ $0.isFinite && (0...1).contains($0) }) ?? true else { return false }
            previousEnd = region.end
        }
        return true
    }

    /// The learned envelope currently has half-second evidence bins carried
    /// in the RGB samples. Keep those source-time boundaries, not phrase/bar
    /// boundaries. Unknown/legacy evidence must never imply a vocal region.
    static func make(samples: [RGBWaveformSample], duration: Double, analyzed: Bool) -> [Self] {
        guard analyzed, duration.isFinite, duration > 0, duration <= 7_200,
              !samples.isEmpty else { return [] }
        let seconds = duration / Double(samples.count)
        var regions: [Self] = []
        var beginning: Int?
        for index in samples.indices {
            let present = samples[index].vocal.isFinite && samples[index].vocal >= 0.48
            if present, beginning == nil { beginning = index }
            if !present, let start = beginning {
                regions.append(.init(start: Double(start) * seconds, end: Double(index) * seconds))
                beginning = nil
            }
        }
        if let start = beginning { regions.append(.init(start: Double(start) * seconds, end: duration)) }
        return regions
    }
}
