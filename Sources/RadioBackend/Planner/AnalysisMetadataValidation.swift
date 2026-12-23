// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Semantic admission for local cache metadata. Byte limits alone do not make
/// decoded values safe for binary timeline searches or DSP/planner arithmetic.
/// These are safety bounds, not musical confidence or candidate-score gates.
enum AnalysisMetadataValidation {
    static func unit(_ value: Double) -> Bool { value.isFinite && (0...1.000_001).contains(value) }
    static func optionalUnit(_ value: Double?) -> Bool { value.map(unit) ?? true }
    static func decibels(_ value: Double?) -> Bool {
        value.map { $0.isFinite && (-200...60).contains($0) } ?? true
    }
    static func embedding(_ values: [Float]) -> Bool {
        values.count <= 4_096 && values.allSatisfy { $0.isFinite && abs($0) <= 1.000_001 }
    }
    static func timeline<T>(_ values: [T], start: (T) -> Double, end: (T) -> Double) -> Bool {
        guard values.count <= 14_400 else { return false }
        var previousEnd = 0.0
        for value in values {
            let first = start(value), last = end(value)
            // Adjacent slices may differ by a few floating-point ULPs after
            // subdivision. One microsecond cannot change a musical placement.
            guard first.isFinite, last.isFinite, first >= 0, first + 0.000_001 >= previousEnd,
                  last > first, last <= 7_200 else { return false }
            previousEnd = last
        }
        return true
    }
    static func key(_ key: MusicalKeyAnalysis) -> Bool {
        unit(key.confidence) && !key.name.isEmpty && key.name.utf8.count <= 128
            && key.camelot.utf8.count <= 32 && CamelotKey(key.camelot) != nil
    }
    static func phrases(_ phrases: PhraseAnalysis) -> Bool {
        unit(phrases.confidence)
            && timeline(phrases.sections, start: { $0.start }, end: { $0.end })
            && phrases.sections.allSatisfy { unit($0.energy) }
    }
    /// Build 322: the stem-derived record's own bounds (`StemDerivedAnalysis.validationIssue`),
    /// with the structure regions held inside the record's duration when it is known.
    static func stemDerived(_ value: StemDerivedAnalysis, duration: TimeInterval?) -> String? {
        value.validationIssue(duration: duration)
    }
    static func intelligence(_ value: TrackAudioIntelligence) -> String? {
        guard embedding(value.embedding), unit(value.energy), unit(value.bassWeight),
              unit(value.brightness), unit(value.rhythmicDensity), unit(value.dynamicRange),
              optionalUnit(value.vocalPresence), decibels(value.loudnessDBFS),
              decibels(value.spectralFluxDBFS) else { return "invalid track descriptors" }
        guard timeline(value.phrases, start: { $0.start }, end: { $0.end }),
              value.phrases.allSatisfy({ phrase in
                  embedding(phrase.embedding) && unit(phrase.energy) && unit(phrase.bassWeight)
                      && unit(phrase.brightness) && unit(phrase.rhythmicDensity)
                      && optionalUnit(phrase.vocalPresence) && decibels(phrase.loudnessDBFS)
                      && decibels(phrase.spectralFluxDBFS)
              }) else { return "invalid phrase descriptors or timeline" }
        if let frames = value.transitionFrames {
            guard timeline(frames, start: { $0.start }, end: { $0.end }),
                  frames.allSatisfy({ frame in
                      unit(frame.energy) && unit(frame.bassWeight) && unit(frame.brightness)
                          && unit(frame.rhythmicDensity) && unit(frame.vocalPresence)
                          && decibels(frame.loudnessDBFS) && decibels(frame.spectralFluxDBFS)
                  }) else { return "invalid transition descriptors or timeline" }
        }
        guard value.vocalRegions.map(VocalWaveformRegion.isValidTimeline) ?? true,
              value.stemVocalEvidence?.isValid ?? true else { return "invalid vocal evidence" }
        return nil
    }
}

extension CachedTrackAnalysis {
    /// Keep independent valid analyses. Invalid components become cache misses
    /// and are regenerated normally; reading alone never deletes a user's cache.
    func validatedMetadata() -> Self {
        var result = self
        if let key = musicalKey, !AnalysisMetadataValidation.key(key) { result.musicalKey = nil }
        if let phrases, !AnalysisMetadataValidation.phrases(phrases) {
            result.phrases = nil; result.phraseGridVersion = nil
            result.intelligence = nil
        }
        if let grid = beatGridMap, !grid.hasValidCoordinates {
            result.beatGridMap = nil; result.beatGridVersion = nil
            result.beatTracker = nil; result.neuralAttemptVersion = nil
            result.phrases = nil; result.phraseGridVersion = nil; result.intelligence = nil
        }
        if let intelligence, AnalysisMetadataValidation.intelligence(intelligence) != nil { result.intelligence = nil }
        if let evidence = stemVocalEvidence, !evidence.isValid { result.stemVocalEvidence = nil }
        // Only the stem-derived component is dropped; `stemDerivedValidationIssue`
        // names the reason for diagnostics.
        if stemDerivedValidationIssue != nil { result.stemDerived = nil }
        return result
    }

    /// Why the cached stem-derived analysis would be dropped on admission, or nil.
    var stemDerivedValidationIssue: String? {
        stemDerived.flatMap { AnalysisMetadataValidation.stemDerived($0, duration: waveform?.duration) }
    }
}
