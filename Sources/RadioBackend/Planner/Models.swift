// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import AVFoundation

enum PhraseKind: String, Codable, CaseIterable, Sendable {
    case intro
    case verse
    case chorus
    case build
    case drop
    case breakdown
    case outro
}

struct PhraseSection: Codable, Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let kind: PhraseKind
    let energy: Double
}

struct PhraseAnalysis: Codable, Equatable, Sendable {
    let sections: [PhraseSection]
    let confidence: Double
}

struct MusicalKeyAnalysis: Codable, Equatable, Sendable {
    let name: String
    let camelot: String
    let confidence: Double
    /// Estimator that produced the key (`nil` for the chroma-profile match,
    /// "skey" for the neural model). Lets a cached key be upgraded once.
    var method: String? = nil
}

/// A performance cue imported from a library provider such as Rekordbox.
/// The model deliberately stores presentation-neutral values so cues can be
/// persisted with a deck session without coupling the audio engine to SwiftUI.
struct DeckHotCue: Codable, Equatable, Hashable, Sendable {
    let slot: Int
    let time: TimeInterval
    let endTime: TimeInterval?
    let name: String
    let colorIndex: Int?
}

/// Arrangement hints, not performance-pad slots. Memory cues must never
/// displace A–P, even when a library contains more than sixteen of them.
struct DeckMemoryCue: Codable, Equatable, Hashable, Sendable {
    let time: TimeInterval
    let endTime: TimeInterval?
    let name: String
    let colorIndex: Int?
}

/// One coherent DSP update used by transition automation. Applying a frame in
/// one call avoids a cascade of intermediate UI states and repeated effect-rack
/// recomputation in the main-actor fallback path.
struct DeckAutomationFrame: Sendable, Equatable {
    var gain: Float
    var lowEQ: Float
    var midEQ: Float
    var highEQ: Float
    var filter: Float
    var lowIsolator: Float
    var echoMix: Float
    var delayMix: Float
    var reverbMix: Float
    var flangerMix: Float
    var distortionMix: Float
    /// nil leaves the existing manual/legacy stem path untouched.
    var stemVocalGain: Float? = nil
}

/// Precomputed musical automation consumed by the control-clock worker without
/// consulting SwiftUI. The 8-ms control worker interpolates the same musical
/// timeline used in PCM audition, sending ordered immediate AUv2 values.
/// This is not sample-rate DSP interpolation. Normal scores use 64 points
/// per bar; short authored gestures use 128, with an 8,193-point ceiling.
struct TransitionAutomationKeyframe: Sendable, Equatable {
    let progress: Double
    let outgoing: DeckAutomationFrame
    let incoming: DeckAutomationFrame
    var permitsOutgoingCut: Bool = false
}
