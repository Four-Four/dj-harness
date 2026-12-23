// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Where a record's low end sits against its own grid, measured from the
/// separated bass stem. Two records with opposite patterns gallop against
/// each other when layered for more than a phrase.
enum BassPattern: String, Codable, CaseIterable, Sendable {
    case onBeat, offbeat, rolling, sparse, unknown
}

struct BassPatternClassification: Codable, Equatable, Sendable {
    var pattern: BassPattern
    /// 0…1 confidence in `pattern`.
    var confidence: Double
    /// Share of bass attack energy within an eighth of a beat of the grid beat.
    var onBeatShare: Double
    /// Share of bass attack energy within an eighth of a beat of the half beat.
    var offbeatShare: Double

    /// Opposite patterns clash when layered; rolling or sparse patterns tolerate either.
    func conflicts(with other: BassPatternClassification) -> Bool {
        let a = pattern, b = other.pattern
        return (a == .onBeat && b == .offbeat) || (a == .offbeat && b == .onBeat)
    }
}

/// Structure inferred from the separated stems: where the drums or the bass
/// drop out for a phrase or more. Bars are the record's own bars.
struct StemStructure: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case intro, outro, breakdown }
    struct Region: Codable, Equatable, Sendable {
        var start: TimeInterval
        var end: TimeInterval
        var kind: Kind
        /// Which stems are absent in the region.
        var drumsAbsent: Bool
        var bassAbsent: Bool
        /// Build 320.1: the drum stem's kick band (40–150 Hz) is absent, the
        /// usual mark of a club intro or outro that keeps its hats running.
        /// Optional so version-1 cache records still decode.
        var kickAbsent: Bool? = nil
    }
    var regions: [Region]
    var introBars: Double?
    var outroBars: Double?

    var breakdowns: [Region] { regions.filter { $0.kind == .breakdown } }
    var intro: Region? { regions.first { $0.kind == .intro } }
    var outro: Region? { regions.last { $0.kind == .outro } }
}

/// Median lag of the record's kick attacks behind its grid beats. Two decks
/// whose grids are locked still flam by the difference of their offsets.
struct KickAttackOffset: Codable, Equatable, Sendable {
    var seconds: Double
    var confidence: Double
    var sampleCount: Int
}

/// Everything derived from the separated stems after separation completes.
/// Stored on the analysis record and copied to the deck at load.
struct StemDerivedAnalysis: Codable, Equatable, Sendable {
    static let currentVersion = 4
    var version: Int = currentVersion
    var bassPattern: BassPatternClassification?
    var structure: StemStructure?
    var kickOffset: KickAttackOffset?
    var analyzedAt: Date = Date()
    /// Build 322: the beat timeline these measurements were folded onto
    /// (`BeatGridMap.stemAnalysisFingerprint`, or `StemDerivedAnalysis.tempoOnlyFingerprint`
    /// when only a BPM was available). Kick lag and beat-relative bass patterns
    /// are meaningless against any other grid; `isCurrent(for:)` says so.
    var gridFingerprint: String? = nil

    var isCurrent: Bool { version == Self.currentVersion }

    /// Current version *and* measured against this deck's present timeline.
    func isCurrent(for grid: BeatGridMap?, bpm: Double?) -> Bool {
        isCurrent && gridFingerprint == Self.fingerprint(grid: grid, bpm: bpm)
    }

    static func fingerprint(grid: BeatGridMap?, bpm: Double?) -> String? {
        if let grid { return grid.stemAnalysisFingerprint }
        guard let bpm, bpm.isFinite, bpm > 0 else { return nil }
        return String(format: "bpm:%.3f", bpm)
    }
}

extension StemDerivedAnalysis {
    /// Cache admission bounds (build 322). Safety for the planner's
    /// arithmetic and binary searches, not musical confidence gates.
    static let maximumStructureRegions = 512
    /// A two-hour record at 40 BPM is 1,200 bars; anything past this is corrupt.
    static let maximumStructureBars = 4_096.0
    /// A kick lag larger than this is a beat at 240 BPM, not an attack offset.
    static let maximumKickOffsetSeconds = 0.25
    static let maximumFingerprintBytes = 64 * 1_024

    /// Why a decoded record must not reach the planner, or nil when every
    /// component is within bounds. `duration` bounds the structure regions
    /// when the record's length is known; otherwise the analyzer's own
    /// two-hour ceiling applies.
    func validationIssue(duration: TimeInterval? = nil) -> String? {
        guard version >= 0, version <= Self.currentVersion else {
            return "stem-derived version \(version) is newer than \(Self.currentVersion)"
        }
        let unit = AnalysisMetadataValidation.unit
        if let bass = bassPattern {
            guard unit(bass.confidence) else { return "bass pattern confidence \(bass.confidence) outside 0...1" }
            guard unit(bass.onBeatShare), unit(bass.offbeatShare) else {
                return "bass shares \(bass.onBeatShare)/\(bass.offbeatShare) outside 0...1"
            }
        }
        if let kick = kickOffset {
            guard kick.seconds.isFinite, abs(kick.seconds) <= Self.maximumKickOffsetSeconds else {
                return "kick offset \(kick.seconds) s outside ±\(Self.maximumKickOffsetSeconds) s"
            }
            guard unit(kick.confidence) else { return "kick offset confidence \(kick.confidence) outside 0...1" }
            guard kick.sampleCount >= 0 else { return "kick offset sample count \(kick.sampleCount) negative" }
        }
        if let structure {
            guard structure.regions.count <= Self.maximumStructureRegions else {
                return "\(structure.regions.count) structure regions, at most \(Self.maximumStructureRegions)"
            }
            let known = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            let limit = (known ?? 7_200) + 1
            var previousEnd = 0.0
            for (index, region) in structure.regions.enumerated() {
                // One microsecond of slack, as for the other cached timelines.
                guard region.start.isFinite, region.end.isFinite, region.start >= 0, region.start < region.end,
                      region.end <= limit, region.start + 0.000_001 >= previousEnd else {
                    return "structure region \(index) (\(region.start)–\(region.end) s) is out of order or out of range"
                }
                previousEnd = region.end
            }
            for (name, bars) in [("intro", structure.introBars), ("outro", structure.outroBars)] {
                if let bars, !(bars.isFinite && bars >= 0 && bars <= Self.maximumStructureBars) {
                    return "\(name) bars \(bars) invalid"
                }
            }
        }
        if let fingerprint = gridFingerprint, fingerprint.utf8.count > Self.maximumFingerprintBytes {
            return "grid fingerprint \(fingerprint.utf8.count) bytes, at most \(Self.maximumFingerprintBytes)"
        }
        return nil
    }
}

extension BeatGridMap {
    /// Stable identity of the beat timeline for stem-derived measurements:
    /// nominal tempo, downbeat index, manual flag and every anchor rounded to
    /// the millisecond. A grid nudge, a tempo correction or a re-analysis
    /// changes it; a re-encode of the same grid does not.
    var stemAnalysisFingerprint: String {
        var parts = [String(format: "%.3f", nominalBPM), "\(downbeatBeatIndex)", manuallyAdjusted == true ? "m" : "a"]
        for anchor in anchors { parts.append(String(format: "%d@%.3f", anchor.beat, anchor.time)) }
        return parts.joined(separator: "|")
    }
}

/// Behaviour that changes what the room hears and has not yet been
/// confirmed by listening ships behind a switch. Each case is one switch in
/// Settings and one line in the diagnostics header.
enum ExperimentalFeature: String, CaseIterable, Sendable {
    case kickAlignment
    case measuredMasking
    case breakdownSwap
    case postDropExit
    case bassPatternGate
    case stemStructure
    case gainStagingDown
    case genreStrategy
    case wholeOverlapScoring
    case touchesAtShortPlaytime
    case percussionBridges
    case musicalBridgeRecovery
    case stemVocalHandovers

    /// Live bridge recovery and stem vocal handovers need listening validation
    /// and are opt-in. Saved choices for the other review features persist.
    var defaultEnabled: Bool { self != .musicalBridgeRecovery && self != .stemVocalHandovers }
}
