// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// The radio player supplies files and transport coordinates. The mixer owns the
/// analysis schema, phrase grid, placement rules and Best ranking.
package enum RadioMixPlacement {
    package struct Track: Sendable {
        fileprivate let deck: MixPlanningDeck

        package var voiceSpans: [Range<Double>]? {
            let audio = deck.audioIntelligence
            return (audio?.stemVocalEvidence?.regions ?? audio?.vocalRegions)?.map { $0.start..<$0.end }
        }
        package var voiceSource: String? {
            if deck.audioIntelligence?.stemVocalEvidence != nil { return "cached vocal stem" }
            return deck.audioIntelligence?.vocalRegions != nil ? "cached voice detector" : nil
        }
        package func downbeat(_ bar: Int) -> Double? {
            guard let grid = deck.beatGridMap, (1...100_000).contains(bar) else { return nil }
            return grid.time(forBeat: Double(grid.downbeatBeatIndex + (bar-1)*4))
        }
        package struct Cue: Sendable {
            package let section: String
            package let start: Double
            package let barsAway: Double
        }

        package struct ListeningPosition: Sendable {
            package let bar: Int?
            package let beatInBar: Int?
            package let currentSection: String?
            package let upcoming: [Cue]
            package let confidence: Double
        }

        package func listeningPosition(at position: Double) -> ListeningPosition? {
            guard position.isFinite, (0..<deck.duration).contains(position),
                  let grid = deck.beatGridMap else { return nil }
            let beat = grid.beat(at: position)
            guard let relativeBeat = Int(exactly: floor(beat - Double(grid.downbeatBeatIndex) + 0.000001)) else { return nil }
            let sections = deck.mergedPhraseEvents ?? deck.energyTimeline
            let current = sections.first { $0.start <= position && position < $0.end }
            let upcoming = sections.lazy.filter { $0.start > position && $0.start < deck.duration }.prefix(3).map {
                Cue(section: $0.kind.rawValue, start: $0.start, barsAway: (grid.beat(at: $0.start) - beat) / 4)
            }
            return ListeningPosition(bar: relativeBeat >= 0 ? relativeBeat / 4 + 1 : nil,
                beatInBar: relativeBeat >= 0 ? relativeBeat % 4 + 1 : nil,
                currentSection: current?.kind.rawValue, upcoming: Array(upcoming), confidence: deck.phraseConfidence)
        }
    }

    package struct Points: Sendable {
        package let exit: Double
        package let entry: Double
        package let sourceSpan: Double
        package let rateRatio: Double
        package let bars: Int
    }

    /// Bounds in the two original recordings. A request never supplies a grid or a playback rate.
    package struct Window: Sendable {
        package let earliestExit: Double
        package let latestFinish: Double
        package let earliestEntry: Double
        package let latestArrival: Double
        package let preferredBars: Int?

        package init(earliestExit: Double = 0, latestFinish: Double = .infinity,
                     earliestEntry: Double = 0, latestArrival: Double = .infinity,
                     preferredBars: Int? = nil) {
            self.earliestExit = earliestExit
            self.latestFinish = latestFinish
            self.earliestEntry = earliestEntry
            self.latestArrival = latestArrival
            self.preferredBars = preferredBars
        }

        func accepts(entry: Double, span: Double) -> Bool {
            entry >= earliestEntry && entry + span <= latestArrival
        }
    }

    private struct SavedAnalysis: Codable {
        let importedGrid: BeatGridMap?
        let record: CachedTrackAnalysis
    }

    /// The caller verifies the downbeat sequence in the imported rekordbox grid.
    /// Uniform grids need only two anchors. Keep the bars of a changing grid.
    private static func importedGrid(times: [Double], downbeat: Int?) -> BeatGridMap? {
        guard let downbeat, times.indices.contains(downbeat), times.count >= 8,
              let first = times.first, let last = times.last, last > first else { return nil }
        let period = (last - first) / Double(times.count - 1)
        guard (40...300).contains(60 / period) else { return nil }
        let uniform = times.enumerated().allSatisfy { abs($0.element - first - Double($0.offset) * period) < 0.002 }
        var indices = [0]
        if !uniform {
            indices += stride(from: downbeat, to: times.count - 1, by: 4).filter { $0 > 0 }
        }
        indices.append(times.count - 1)
        let grid = BeatGridMap(nominalBPM: 60 / period, downbeatBeatIndex: downbeat,
            anchors: indices.map { BeatGridAnchor(beat: $0, time: times[$0], confidence: 1) },
            confidence: 1, downbeatConfidence: 1)
        return grid.isUsable ? grid : nil
    }

    package static func prepare(url: URL, id: String, title: String, genre: String, key: String,
        bpm: Double?, duration: Double, beatTimes: [Double], firstDownbeat: Int?,
        mixerRecord: URL?, radioCache: URL?, cachedOnly: Bool = false) throws -> Track? {
        guard (1...7_200).contains(duration) else { return nil }
        try Task.checkCancellation()
        let metadata = RekordboxTrack(id: id, title: title, artist: "", album: "", genre: genre, key: key,
            bpm: bpm, duration: duration, filePath: url.path)
        func track(_ record: CachedTrackAnalysis) -> Track? {
            guard record.phraseGridVersion == TrackAnalysisDatabase.currentPhraseGridVersion,
                  var deck = MixPlanningDeck.cached(track: metadata, record: record),
                  MeterMixPolicy.hasReliableMeter(deck.beatGridMap) else { return nil }
            deck.url = url
            deck.duration = duration
            if let stem = record.stemVocalEvidence { deck.audioIntelligence?.stemVocalEvidence = stem }
            return Track(deck: deck)
        }
        let existing = mixerRecord.flatMap { TrackAnalysisDatabase.readPlanningRecord(at: $0) }
        if let existing, let ready = track(existing) { return ready }
        let imported = importedGrid(times: beatTimes, downbeat: firstDownbeat)
        if let radioCache,
           let data = try? WaveformBlobStore.boundedRead(radioCache, maximumBytes: 16 * 1_024 * 1_024),
           let saved = try? PropertyListDecoder().decode(SavedAnalysis.self, from: data),
           saved.importedGrid == imported, let ready = track(saved.record.validatedMetadata()) { return ready }

        if cachedOnly { return nil }
        let analysis = try TrackAnalyzer.analyze(url: url, tempoHint: imported?.nominalBPM ?? bpm,
            includeKeyAnalysis: CamelotKey(key) == nil)
        try Task.checkCancellation()
        let grid = existing?.beatGridMap.flatMap { MeterMixPolicy.hasReliableMeter($0) ? $0 : nil }
            ?? imported ?? analysis.beatGridMap
        guard MeterMixPolicy.hasReliableMeter(grid) else { return nil }
        let phrases = PhraseAnalyzer.analyze(rgbWaveform: analysis.rgbWaveform, levelEnvelope: analysis.levelEnvelope,
            levelEnvelopeRate: analysis.levelEnvelopeRate, bpm: grid.nominalBPM,
            beatOffset: grid.downbeatOffset, duration: duration)
        var audio = TrackIntelligenceAnalyzer.analyze(rgbWaveform: analysis.rgbWaveform, duration: duration,
            phrases: phrases, levelEnvelope: analysis.levelEnvelope, levelEnvelopeRate: analysis.levelEnvelopeRate)
        audio?.vocalRegions = analysis.vocalEvidenceAvailable == true ? analysis.vocalWaveformRegions : nil
        let record = CachedTrackAnalysis(musicalKey: existing?.musicalKey ?? analysis.musicalKey,
            phrases: phrases, phraseGridVersion: TrackAnalysisDatabase.currentPhraseGridVersion,
            beatGridMap: grid, beatGridVersion: grid.version, intelligence: audio,
            stemVocalEvidence: existing?.stemVocalEvidence, stemDerived: existing?.stemDerived, updatedAt: Date())
        try Task.checkCancellation()
        guard let ready = track(record) else { return nil }
        if let radioCache, let data = try? PropertyListEncoder().encode(SavedAnalysis(importedGrid: imported, record: record)) {
            try? FileManager.default.createDirectory(at: radioCache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: radioCache, options: .atomic)
        }
        return ready
    }

    package static func choose(from source: Track, position: Double, soloStart: Double,
        to destination: Track, id: String, window: Window = Window()) throws -> Points? {
        var out = source.deck
        var inc = destination.deck
        guard let a = out.beatGridMap, let b = inc.beatGridMap, out.url != nil,
              position.isFinite, soloStart.isFinite, position < out.duration else { return nil }
        out.index = 0
        inc.index = 1
        out.currentTime = position
        var planner = MixPlanner()
        planner.bestChoice = true
        planner.continuousMixEnabled = true
        // Radio can play consecutive blends. Explicit play-through and
        // protected phrases still constrain the window, as does the live head.
        planner.soloProtection = nil
        planner.requestedTransitionStyle = .layeredBlend
        planner.experimental.remove(.percussionBridges)
        // Radio renders two full mixes. A placement that needs another deck's
        // FX or isolated stems cannot be performed on this signal path.
        planner.placementWindow = window
        // Prefer the requested length among safe placements. If it cannot fit,
        // relax only the length. Never slide a selected plan across a beat.
        // Search each long duration explicitly. An inexpensive short fallback
        // must not consume both attempts while a full overlap is available.
        let attempts: [Int?] = window.preferredBars == 16 ? [16, 32, nil] : [32, 16, nil]
        for limit in attempts {
            try Task.checkCancellation()
            planner.maximumTransitionBars = limit ?? 32
            planner.requiredTransitionBars = limit
            guard let plan = try? planner.makeTransitionPlan(outgoing: out, incoming: inc,
                candidateID: id, suggestedEntryTime: window.earliestEntry > 0 ? window.earliestEntry : nil,
                desiredHandoffTime: nil, allowConservativeFallback: true),
                plan.vocalArrangement?.needsVocalSeparation != true, plan.stemVocalHandover == nil,
                !plan.percussionBridge, !plan.isSequentialFade, plan.startTime >= position else { continue }
            let beats = plan.bars * 4
            let startBeat = a.beat(at: plan.startTime), entryBeat = b.beat(at: plan.incomingEntryTime)
            let outSpan = a.time(forBeat: startBeat + Double(beats)) - plan.startTime
            let inSpan = b.time(forBeat: entryBeat + Double(beats)) - plan.incomingEntryTime
            let ratio = inSpan / outSpan
            guard outSpan > 0, (0.94...1.06).contains(ratio),
                  plan.startTime >= window.earliestExit, plan.startTime + outSpan <= window.latestFinish,
                  window.accepts(entry: plan.incomingEntryTime, span: inSpan),
                  plan.startTime + outSpan <= out.duration, plan.incomingEntryTime + inSpan <= inc.duration else { continue }
            // Radio uses one pitch-locked rate across the overlap. Reject a pair
            // of changing grids if any beat would drift by more than 25 ms.
            let staysInTime = (0...beats).allSatisfy { i in
                let elapsed = a.time(forBeat: startBeat + Double(i)) - plan.startTime
                let incoming = b.time(forBeat: entryBeat + Double(i)) - plan.incomingEntryTime
                return abs(elapsed - incoming / ratio) <= 0.025
            }
            if staysInTime {
                return Points(exit: plan.startTime, entry: plan.incomingEntryTime, sourceSpan: outSpan,
                    rateRatio: ratio, bars: plan.bars)
            }
        }
        return nil
    }
}
