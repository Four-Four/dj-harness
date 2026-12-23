// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Small copy-on-write value snapshot: no ObservableObjects, images, transport
/// handles, waveform pyramids, library references or audio processors.
struct MixPlanningDeck: Equatable, Sendable {
    var index = -1
    var title = ""
    var genre = ""
    var musicalKey: String? = nil
    var keyConfidence: Double? = nil
    var url: URL? = nil
    var bpm: Double? = nil
    var effectiveBPM: Double? = nil
    var waveformPlaybackRate: Double = 1
    var currentTime: Double = 0
    var duration: Double = 0
    var downbeatOffset: Double = 0
    var beatGridMap: BeatGridMap? = nil
    var audioIntelligence: TrackAudioIntelligence? = nil
    var stemDerived: StemDerivedAnalysis? = nil
    /// Source position at which this record was started, when the controller
    /// knows it. An entry near the intro lets Best-choice cap the playtime.
    var enteredAtSeconds: Double? = nil
    var programmeLoudnessDBFS: Double? = nil
    var sessionLoudnessDBFS: Double? = nil
    var phraseSections: [PhraseSection] = []
    /// `phraseSections` with consecutive same-kind runs merged, computed once
    /// per snapshot (`prepareDerivedTimelines`); nil until prepared.
    var mergedPhraseEvents: [PhraseSection]? = nil
    /// `phraseSections` sorted by start, computed once per snapshot; falls back to sorting when unprepared.
    var sortedPhraseSections: [PhraseSection]? = nil
    var energyTimeline: [PhraseSection] { sortedPhraseSections ?? phraseSections.sorted { $0.start < $1.start } }
    var phraseConfidence: Double = 0
    var hotCues: [DeckHotCue] = []
    var memoryCues: [DeckMemoryCue] = []
    var isLooping = false
    var controls = TransitionEnvelope.DeckControls(gain: 0.86, low: 0, mid: 0, high: 0,
        filter: 0, lowIsolator: 0, tempoPercent: 0, effectsEnabled: true, masterTempoEnabled: true,
        echo: 0, echoBeats: 1, delay: 0, delayBeats: 0.5, reverb: 0, flanger: 0,
        flangerBeats: 4, distortion: 0, vocalsEnabled: true, instrumentsEnabled: true, drumsEnabled: true)
    var gain: Float { controls.gain }

    static func cached(track: RekordboxTrack, record: CachedTrackAnalysis) -> Self? {
        guard let audio = record.intelligence, audio.isCurrent,
              let bpm = record.beatGridMap?.nominalBPM ?? track.bpm,
              bpm.isFinite, bpm > 0 else { return nil }
        let duration = max(record.waveform?.duration ?? track.duration, audio.phrases.last?.end ?? 0)
        guard duration.isFinite, duration > 0, duration <= 7_200 else { return nil }
        var value = Self()
        value.title = track.title
        value.genre = track.genre
        let key = TrackKeyResolution.resolve(analyzed: record.musicalKey, imported: track.key)
        value.musicalKey = key?.camelot
        value.keyConfidence = key?.confidence
        value.hotCues = track.hotCues
        value.memoryCues = track.memoryCues
        value.duration = duration
        value.bpm = bpm
        value.effectiveBPM = bpm
        value.audioIntelligence = audio
        // Build 323: grid-relative facts are only as good as the grid they
        // were folded onto; screening must not rank on stale or corrupt ones.
        value.stemDerived = record.stemDerived.flatMap {
            $0.isCurrent(for: record.beatGridMap, bpm: bpm) && $0.validationIssue(duration: duration) == nil ? $0 : nil
        }
        value.programmeLoudnessDBFS = ProgrammeLevelReference.level(audio)
        value.phraseSections = audio.phrases.map {
            PhraseSection(start: $0.start, end: $0.end, kind: $0.kind, energy: $0.energy)
        }
        value.phraseConfidence = record.phrases?.confidence ?? 0.72
        value.prepareDerivedTimelines()
        value.beatGridMap = record.beatGridMap?.upgradedForPlayback
        value.downbeatOffset = value.beatGridMap?.downbeatOffset ?? 0
        return value
    }
}

extension MixPlanningDeck {
    /// Precomputes the per-snapshot timelines the placement searches would
    /// otherwise re-derive for every candidate.
    mutating func prepareDerivedTimelines() {
        let barDuration = bpm.map { $0 > 0 ? 240 / $0 : 0 } ?? 0
        sortedPhraseSections = phraseSections.sorted { $0.start < $1.start }
        mergedPhraseEvents = MixHandoffRules.musicalEvents(from: phraseSections, barDuration: barDuration)
    }
}
