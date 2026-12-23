// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// A compact, piecewise-linear representation of a track's actual beat
/// timeline. A single BPM/offset pair cannot represent records with local
/// timing movement or a grid fit that slowly diverges later in the track.
struct BeatGridAnchor: Codable, Equatable, Sendable {
    let beat: Int
    let time: TimeInterval
    let confidence: Double
}

struct BeatGridMap: Codable, Equatable, Sendable {
    static let currentVersion = 13

    let version: Int
    let nominalBPM: Double
    let downbeatBeatIndex: Int
    let anchors: [BeatGridAnchor]
    let confidence: Double
    /// Nil in legacy files. This is meter evidence, not beat/tempo confidence.
    let downbeatConfidence: Double?
    var manuallyAdjusted: Bool? = nil

    init(
        version: Int = currentVersion,
        nominalBPM: Double,
        downbeatBeatIndex: Int,
        anchors: [BeatGridAnchor],
        confidence: Double,
        downbeatConfidence: Double? = nil
    ) {
        self.version = version
        self.nominalBPM = nominalBPM
        self.downbeatBeatIndex = downbeatBeatIndex
        self.anchors = anchors
            .filter { $0.beat >= 0 && $0.time.isFinite && $0.time >= 0 && $0.confidence.isFinite }
            .sorted { $0.beat < $1.beat }
        self.confidence = min(max(confidence.isFinite ? confidence : 0, 0), 1)
        self.downbeatConfidence = downbeatConfidence.map { min(max($0.isFinite ? $0 : 0, 0), 1) }
    }

    var isUsable: Bool {
        version == Self.currentVersion && hasValidCoordinates
    }

    /// Independent of schema age: safe older grids must remain available to
    /// the existing calibration/refresh path, not be mistaken for corruption.
    var hasValidCoordinates: Bool {
        nominalBPM.isFinite
            && (1...1_000).contains(nominalBPM)
            && (-1_000_000...1_000_000).contains(downbeatBeatIndex)
            && confidence.isFinite && (0...1).contains(confidence)
            && (downbeatConfidence.map { $0.isFinite && (0...1).contains($0) } ?? true)
            && (2...250_000).contains(anchors.count)
            // Codable bypasses the convenience initializer. Validate decoded
            // coordinates too, before caches can admit them to live tracking.
            && anchors.allSatisfy {
                (0...1_000_000).contains($0.beat) && $0.time.isFinite && (0...86_400).contains($0.time)
                    && $0.confidence.isFinite && (0...1).contains($0.confidence)
            }
            && zip(anchors, anchors.dropFirst()).allSatisfy {
                $0.beat < $1.beat && $0.time < $1.time
            }
    }

    var beatOffset: TimeInterval {
        time(forBeat: 0)
    }

    /// v1's recursive section fit could accumulate each section's phase and
    /// tempo error. Never feed those warped anchors back into playback while
    /// a cached waveform is being recalibrated. Preserve the independently
    /// fitted global tempo and beat-one identity, not the accumulated warp.
    var upgradedForPlayback: BeatGridMap? {
        if isUsable { return self }
        if (2..<Self.currentVersion).contains(version) {
            var upgraded = BeatGridMap(nominalBPM: nominalBPM, downbeatBeatIndex: downbeatBeatIndex,
                                      anchors: anchors, confidence: confidence,
                                      downbeatConfidence: version >= 6 ? downbeatConfidence : nil)
            upgraded.manuallyAdjusted = manuallyAdjusted
            return upgraded.isUsable ? upgraded : nil
        }
        guard version == 1, nominalBPM.isFinite, nominalBPM > 0,
              let first = anchors.first, let last = anchors.last,
              first.beat >= 0, first.time.isFinite, first.time >= 0,
              last.beat > first.beat else { return nil }
        let upgraded = BeatGridMap(nominalBPM: nominalBPM, downbeatBeatIndex: downbeatBeatIndex,
                           anchors: [first, BeatGridAnchor(beat: last.beat,
                               time: first.time + Double(last.beat - first.beat) * 60 / nominalBPM,
                               confidence: min(last.confidence, 0.65))],
                           confidence: min(confidence, 0.65))
        return upgraded.isUsable ? upgraded : nil
    }

    var downbeatOffset: TimeInterval {
        time(forBeat: Double(downbeatBeatIndex))
    }

    func withDownbeat(_ result: DownbeatAnalysis.Result) -> BeatGridMap {
        var result = BeatGridMap(nominalBPM: nominalBPM, downbeatBeatIndex: result.beatIndex,
                    anchors: anchors, confidence: confidence, downbeatConfidence: result.confidence)
        result.manuallyAdjusted = manuallyAdjusted
        return result
    }

    func time(forBeat beat: Double) -> TimeInterval {
        guard nominalBPM > 0, let first = anchors.first else { return 0 }
        guard anchors.count > 1 else {
            return max(0, first.time + (beat - Double(first.beat)) * 60 / nominalBPM)
        }
        let segment = anchorSegment(forBeat: beat)
        let lower = anchors[segment]
        let upper = anchors[min(segment + 1, anchors.count - 1)]
        let beatSpan = Double(upper.beat) - Double(lower.beat)
        guard beatSpan > 0 else { return lower.time }
        let secondsPerBeat = (upper.time - lower.time) / beatSpan
        return max(0, lower.time + (beat - Double(lower.beat)) * secondsPerBeat)
    }

    func beat(at time: TimeInterval) -> Double {
        guard nominalBPM > 0, let first = anchors.first else { return 0 }
        guard anchors.count > 1 else {
            return Double(first.beat) + (time - first.time) * nominalBPM / 60
        }
        let segment = anchorSegment(forTime: time)
        let lower = anchors[segment]
        let upper = anchors[min(segment + 1, anchors.count - 1)]
        let timeSpan = upper.time - lower.time
        guard timeSpan > 0 else { return Double(lower.beat) }
        return Double(lower.beat)
            + (time - lower.time) * (Double(upper.beat) - Double(lower.beat)) / timeSpan
    }

    func alignedBarTime(
        near time: TimeInterval,
        rule: FloatingPointRoundingRule
    ) -> TimeInterval {
        let bar = ((beat(at: time) - Double(downbeatBeatIndex)) / 4).rounded(rule)
        return self.time(forBeat: Double(downbeatBeatIndex) + bar * 4)
    }

    private func anchorSegment(forBeat beat: Double) -> Int {
        guard anchors.count > 1 else { return 0 }
        if beat <= Double(anchors[0].beat) { return 0 }
        if beat >= Double(anchors[anchors.count - 1].beat) { return anchors.count - 2 }
        var lower = 0
        var upper = anchors.count - 1
        while lower + 1 < upper {
            let middle = (lower + upper) / 2
            if Double(anchors[middle].beat) <= beat {
                lower = middle
            } else {
                upper = middle
            }
        }
        return lower
    }

    private func anchorSegment(forTime time: TimeInterval) -> Int {
        guard anchors.count > 1 else { return 0 }
        if time <= anchors[0].time { return 0 }
        if time >= anchors[anchors.count - 1].time { return anchors.count - 2 }
        var lower = 0
        var upper = anchors.count - 1
        while lower + 1 < upper {
            let middle = (lower + upper) / 2
            if anchors[middle].time <= time {
                lower = middle
            } else {
                upper = middle
            }
        }
        return lower
    }
}

struct BeatGridTransitionFit: Equatable, Sendable {
    let driftSeconds: TimeInterval
    let confidence: Double
}

enum BeatGridTransitionPreflight {
    /// Predicts how far two local beat maps will separate over an overlap when
    /// played at the existing nominal Sync ratio. The placement pass uses this
    /// to rank or reject risky grids before the PCM auditioner renders the
    /// surviving candidate overlap.
    static func assess(
        outgoing: BeatGridMap,
        outgoingStart: TimeInterval,
        incoming: BeatGridMap,
        incomingStart: TimeInterval,
        beats: Int
    ) -> BeatGridTransitionFit? {
        guard outgoing.isUsable, incoming.isUsable, beats > 0,
              outgoing.nominalBPM > 0, incoming.nominalBPM > 0 else { return nil }
        let outgoingBeat = outgoing.beat(at: outgoingStart)
        let incomingBeat = incoming.beat(at: incomingStart)
        let outgoingDuration = outgoing.time(forBeat: outgoingBeat + Double(beats)) - outgoingStart
        let incomingDuration = incoming.time(forBeat: incomingBeat + Double(beats)) - incomingStart
        guard outgoingDuration > 0, incomingDuration > 0 else { return nil }
        let nominalIncomingRate = outgoing.nominalBPM / incoming.nominalBPM
        let incomingWallDuration = incomingDuration / max(nominalIncomingRate, 0.01)
        return BeatGridTransitionFit(
            driftSeconds: incomingWallDuration - outgoingDuration,
            confidence: min(outgoing.confidence, incoming.confidence)
        )
    }
}
