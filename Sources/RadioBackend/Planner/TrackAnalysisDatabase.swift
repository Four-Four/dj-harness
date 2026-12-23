// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

struct CachedWaveformAnalysis: Codable, Equatable, Sendable {
    let duration: TimeInterval
}

struct CachedTrackAnalysis: Codable, Equatable, Sendable {
    var musicalKey: MusicalKeyAnalysis?
    var phrases: PhraseAnalysis?
    var phraseGridVersion: Int? = nil
    var beatGridMap: BeatGridMap? = nil
    var beatGridVersion: Int? = nil
    /// Neural tracker that placed `beatGridMap`; nil for transient-only grids,
    /// which are re-analysed once when the tracker is available.
    var beatTracker: String? = nil
    /// `NeuralAnalysisPolicy.attemptVersion` once the neural tracker has run
    /// for this record, whether or not its fit was accepted. A transient grid
    /// with this set is a deliberate fallback, not work still to be done.
    var neuralAttemptVersion: Int? = nil
    var intelligence: TrackAudioIntelligence? = nil
    var stemVocalEvidence: StemVocalEvidence? = nil
    /// Bass pattern, stem-derived structure and kick attack offset, computed
    /// once the separated stems are available.
    var stemDerived: StemDerivedAnalysis? = nil
    var waveform: CachedWaveformAnalysis? = nil
    var updatedAt: Date
}

enum TrackAnalysisDatabase {
    // v9 keeps the four-bar phrase lattice on the accepted first downbeat.
    // Novelty selects boundaries on that lattice; it cannot shift every
    // standard 16-bar phrase because of one off-lattice energy change.
    static let currentPhraseGridVersion = 9
    private struct RecordEnvelope: Codable {
        var version = 3
        let record: CachedTrackAnalysis
        var waveformBlob: String? = nil
    }
    /// Read-only for other players. Never opens, migrates or writes the mixer's store.
    static func readPlanningRecord(at url: URL) -> CachedTrackAnalysis? {
        guard let data = try? WaveformBlobStore.boundedRead(url, maximumBytes: 16 * 1_024 * 1_024),
              let envelope = try? JSONDecoder().decode(RecordEnvelope.self, from: data),
              [2, 3].contains(envelope.version) else { return nil }
        return envelope.record.validatedMetadata()
    }
}
