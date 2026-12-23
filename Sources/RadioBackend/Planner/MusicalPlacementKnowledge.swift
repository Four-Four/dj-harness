// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Arrangement evidence, not lyric or melody recognition. All times are source
/// seconds. Preferences may rank safe plans; they never relax an admission gate.
enum MusicalPlacementKnowledge {
    enum Character { case unknown, vocalHouse, percussion, melodic, sparse }

    struct Geometry: Equatable {
        let bars: Int
        let approachBars: Int
        var handoff: Double { Double(approachBars) / Double(bars) }
    }

    struct Sample: Sendable {
        var energy = 0.0, bass = 0.0, density = 0.0, voice = 0.0
    }

    /// Bar-resolution prefix sums make context queries constant-time inside
    /// the paired search. Fine vocal evidence comes from stems when available.
    struct Timeline: Sendable {
        let audio: TrackAudioIntelligence
        let bar: Double
        let duration: Double
        let confidence: Double
        private let sums: [Sample]

        init?(_ deck: MixPlanningDeck) {
            guard let bpm = deck.bpm, bpm.isFinite, (40...300).contains(bpm),
                  deck.duration.isFinite, (1...7_200).contains(deck.duration),
                  let audio = deck.audioIntelligence, audio.isCurrent,
                  audio.transitionFrames?.isEmpty == false else { return nil }
            self.audio = audio; bar = 240 / bpm; duration = deck.duration
            confidence = deck.phraseConfidence.isFinite ? min(max(deck.phraseConfidence, 0), 1) : 0
            var values = [Sample()]
            for index in 0..<Int(ceil(duration / bar)) {
                if index.isMultiple(of: 128), Task.isCancelled { return nil }
                let time = min((Double(index) + 0.5) * bar, duration - 0.001)
                let frame = audio.transitionFrame(at: time)
                let previous = values.last!
                values.append(Sample(energy: previous.energy + (frame?.energy ?? audio.energy),
                    bass: previous.bass + (frame?.bassWeight ?? audio.bassWeight),
                    density: previous.density + (frame?.rhythmicDensity ?? audio.rhythmicDensity),
                    voice: previous.voice + audio.vocalEvidence(at: time)))
            }
            sums = values
        }

        func mean(_ start: Double, _ end: Double) -> Sample {
            guard start.isFinite, end.isFinite, end > start else { return Sample() }
            let a = min(max(Int(floor(min(max(start, 0), duration) / bar)), 0), sums.count - 1)
            let b = min(max(Int(ceil(min(max(end, 0), duration) / bar)), a), sums.count - 1)
            guard b > a else { return Sample() }
            let n = Double(b - a), first = sums[a], last = sums[b]
            return Sample(energy: (last.energy - first.energy) / n, bass: (last.bass - first.bass) / n,
                density: (last.density - first.density) / n, voice: (last.voice - first.voice) / n)
        }

        func arrival(at time: Double) -> Double {
            guard time >= bar * 2, time + bar * 2 <= duration else { return 0 }
            let before = mean(time - 2 * bar, time), after = mean(time, time + 2 * bar)
            return max(after.energy - before.energy, after.bass - before.bass) * min(after.density / 0.5, 1)
        }

        /// A newly arrived, measured payoff deserves a few bars of exposure.
        /// A repeated classifier label with unchanged audio earns no protection.
        func freshPayoff(at time: Double) -> Double {
            guard confidence >= 0.6, let phrase = audio.phrase(at: time),
                  phrase.kind == .drop || phrase.kind == .chorus,
                  time >= phrase.start, time < min(phrase.end, phrase.start + 8 * bar) else { return 0 }
            return min(max((arrival(at: phrase.start) - 0.10) / 0.25, 0), 1) * confidence
        }

        func unfinishedBuild(at time: Double) -> Double {
            guard confidence >= 0.6, let phrase = audio.phrase(at: time), phrase.kind == .build,
                  phrase.end > time, phrase.end - time <= 8 * bar,
                  let next = audio.phrase(at: phrase.end + 0.001), next.kind == .drop || next.kind == .chorus else { return 0 }
            return min(max((arrival(at: phrase.end) - 0.10) / 0.25, 0), 1) * confidence
        }

        func exitOpportunity(at time: Double) -> Double {
            let before = mean(time - 2 * bar, time), after = mean(time, time + 2 * bar)
            if before.voice > 0.55, after.voice < 0.18 { return 1 }
            if before.bass - after.bass > 0.2, after.density > 0.35 { return 0.8 }
            if confidence >= 0.6, let phrase = audio.phrase(at: time),
               phrase.kind == .drop || phrase.kind == .chorus,
               abs(time - phrase.start - 8 * bar) < bar * 0.55, arrival(at: phrase.start) > 0.18 { return 0.75 }
            return 0
        }

        /// Additional candidate windows: completed vocal runs, measured bass
        /// releases/arrivals, and an established payoff. Labels alone are not
        /// sufficient. These candidates still get snapped and auditioned.
        func eventTimes() -> [Double] {
            var events: [(time: Double, strength: Double)] = []
            for index in 2..<max(sums.count - 3, 2) {
                if index.isMultiple(of: 128), Task.isCancelled { return [] }
                let time = Double(index) * bar
                let before = mean(time - 2 * bar, time), after = mean(time, time + 2 * bar)
                let vocalEnd = before.voice > 0.55 && after.voice < 0.18 ? before.voice - after.voice : 0
                let bassRelease = after.density > 0.35 ? max(before.bass - after.bass - 0.15, 0) : 0
                let strength = max(vocalEnd, bassRelease, max(arrival(at: time) - 0.15, 0))
                if strength > 0.12 { events.append((time, strength)) }
            }
            if confidence >= 0.6 {
                for phrase in audio.phrases where phrase.kind == .drop || phrase.kind == .chorus {
                    let time = phrase.start + 8 * bar
                    if time < phrase.end, arrival(at: phrase.start) > 0.18 {
                        events.append((time, arrival(at: phrase.start)))
                    }
                }
            }
            var selected: [Double] = []
            for event in events.sorted(by: { $0.strength == $1.strength ? $0.time < $1.time : $0.strength > $1.strength }) {
                if !selected.contains(where: { abs($0 - event.time) < bar * 4 }) { selected.append(event.time) }
                if selected.count == 32 { break }
            }
            return selected.sorted()
        }
    }

    /// Extra lengths are earned by a measured approach into an arrival: a
    /// 16-bar approach + 8-bar release, or 32 + 16. Existing 16/32/64 choices
    /// remain available. No extra length is inferred from a genre tag alone.
    static func eventGeometries(incoming: Timeline, boundaries: [MixStructureBoundary]) -> [Geometry] {
        var result: [Geometry] = []
        for boundary in boundaries where boundary.time > 0 {
            guard incoming.arrival(at: boundary.time) >= 0.15 else { continue }
            let approach = (boundary.time - boundary.before.start) / incoming.bar
            for shape in [Geometry(bars: 24, approachBars: 16), Geometry(bars: 48, approachBars: 32)] {
                guard abs(approach - Double(shape.approachBars)) < 0.55 else { continue }
                let entry = boundary.time - Double(shape.approachBars) * incoming.bar
                let opening = incoming.mean(entry, entry + 4 * incoming.bar)
                guard opening.voice < 0.25, opening.density > 0.25 else { continue }
                if !result.contains(shape) { result.append(shape) }
            }
        }
        return result
    }

    static func character(genre: String, audio: Sample) -> Character {
        let genre = genre.lowercased()
        if genre.contains("house"), audio.voice >= 0.25 { return .vocalHouse }
        if genre.contains("trance") || genre.contains("melodic") || genre.contains("progressive") { return .melodic }
        if (genre.contains("techno") || genre.contains("hardgroove") || genre.contains("hard groove")),
           audio.voice < 0.2, audio.density > 0.55 { return .percussion }
        if (genre.contains("minimal") || genre.contains("dub")), audio.density < 0.5 { return .sparse }
        return .unknown
    }

    struct Assessment: Sendable {
        var completionPenalty = 0.0
        var contextPenalty = 0.0
        var bassContentionPenalty = 0.0
        var vocalContentionPenalty = 0.0
        var genrePreference = 0.0
        var entrySpace = 0.0
        var exitOpportunity = 0.0
        var adjustment: Double {
            min(entrySpace + exitOpportunity + genrePreference, 0.16)
                - min(completionPenalty + contextPenalty + bassContentionPenalty + vocalContentionPenalty, 0.34)
        }
        var diagnosticSummary: String {
            String(format: "musicalPlacement[completion=%.3f postContext=%.3f bassConflict=%.3f vocalConflict=%.3f exit=%.3f genre=%.3f entrySpace=%.3f net=%+.3f]",
                   completionPenalty, contextPenalty, bassContentionPenalty, vocalContentionPenalty,
                   exitOpportunity, genrePreference, entrySpace, adjustment)
        }
    }

    /// Keep distinct musical locations in the bounded descriptor comparison,
    /// not only many styles starting within the same couple of bars.
    static func locationRepresentatives(starts: [Double], entries: [Double], sourceBar: Double,
                                        incomingBar: Double, limit: Int = 3) -> [Int] {
        guard starts.count == entries.count, sourceBar > 0, incomingBar > 0, limit > 0 else { return [] }
        var selected: [Int] = []
        for index in starts.indices {
            if !selected.contains(where: {
                abs(starts[$0] - starts[index]) < sourceBar * 8 && abs(entries[$0] - entries[index]) < incomingBar * 8
            }) { selected.append(index) }
            if selected.count == limit { break }
        }
        return selected
    }

    static func assess(outgoing: Timeline, incoming: Timeline, outgoingGenre: String, incomingGenre: String,
                       start: Double, entry: Double, bars: Int, handoff: Double, style: MagicMixStyle,
                       intent: MagicMixEnergy) -> Assessment {
        let sourceHandoff = start + Double(bars) * outgoing.bar * handoff
        let destinationHandoff = entry + Double(bars) * incoming.bar * handoff
        let cutsSource = [.echoCut, .brake, .backspin].contains(style)
        let sourceEnd = cutsSource ? sourceHandoff : start + Double(bars) * outgoing.bar
        let destinationEnd = entry + Double(bars) * incoming.bar
        let outgoingEnd = outgoing.mean(sourceEnd - outgoing.bar, sourceEnd + outgoing.bar)
        let outgoingBefore = outgoing.mean(sourceEnd - 3 * outgoing.bar, sourceEnd - outgoing.bar)
        let opening = incoming.mean(entry, entry + 4 * incoming.bar)
        let arrival = incoming.arrival(at: destinationHandoff)
        let sourceLead = outgoing.mean(max(start, sourceHandoff - 8 * outgoing.bar), sourceHandoff)
        let destinationLead = incoming.mean(max(entry, destinationHandoff - 8 * incoming.bar), destinationHandoff)
        let sourceRelease = outgoing.mean(sourceHandoff, min(sourceHandoff + 4 * outgoing.bar, outgoing.duration))
        var result = Assessment()
        // Fade/cut across a continuing vocal, not simply any vocal somewhere
        // in the outgoing passage. Existing vocal choreography still applies.
        result.completionPenalty = min(outgoingEnd.voice, outgoingBefore.voice) > 0.5 ? 0.12 : 0
        result.completionPenalty += outgoing.freshPayoff(at: sourceHandoff) * 0.16
        let substitutesPayoff = intent.isHeating && arrival >= 0.18
        result.completionPenalty += outgoing.unfinishedBuild(at: sourceHandoff) * (substitutesPayoff ? 0.03 : 0.14)
        // Judge what the new master does AFTER the overlap too. Cooling may
        // deliberately land in space, but an unplanned collapse still matters.
        if destinationEnd + 8 * incoming.bar <= incoming.duration {
            let first = incoming.mean(destinationEnd, destinationEnd + 2 * incoming.bar)
            let following = incoming.mean(destinationEnd + 2 * incoming.bar, destinationEnd + 8 * incoming.bar)
            result.contextPenalty = min(max(first.energy - following.energy - 0.12, 0) * 0.35, 0.12)
                * (intent == .cool ? 0.5 : 1)
        }
        let track = incoming.mean(0, incoming.duration)
        // Continuous local opportunity scores replace the former all-or-zero
        // labels. They distinguish a real opening or release even when the
        // phrase classifier calls every section a verse or drop.
        let openingVoiceSpace = min(max((0.42 - opening.voice) / 0.42, 0), 1)
        let openingBassSpace = min(max((track.bass - opening.bass + 0.08) / 0.30, 0), 1)
        let openingPulse = min(max((opening.density - 0.20) / 0.45, 0), 1)
        result.entrySpace = (openingVoiceSpace * 0.55 + openingBassSpace * 0.30 + openingPulse * 0.15) * 0.07

        let naturalBassRelease = min(max(sourceLead.bass - sourceRelease.bass, 0), 0.35)
        let measuredExit = outgoing.exitOpportunity(at: sourceHandoff)
        result.exitOpportunity = min(measuredExit * 0.06 + naturalBassRelease * 0.20 + min(max(arrival, 0), 0.3) * 0.10, 0.11)

        let rawBassContention = sqrt(min(max(sourceLead.bass, 0), 1) * min(max(destinationLead.bass, 0), 1))
            * sqrt(min(max(sourceLead.density, 0), 1) * min(max(destinationLead.density, 0), 1))
        // Rank the untouched passages. A later EQ or stem move can execute a
        // good handoff, but it must not make a naturally crowded pairing look
        // spacious during selection.
        result.bassContentionPenalty = min(max(rawBassContention - 0.24, 0) * 0.24, 0.14)

        let rawVocalContention = sqrt(min(max(sourceLead.voice, 0), 1) * min(max(destinationLead.voice, 0), 1))
        result.vocalContentionPenalty = min(max(rawVocalContention - 0.12, 0) * 0.30, 0.14)
        // Genre only breaks close choices when local audio supplies a musical
        // change. Uniform or mistagged material keeps the existing scorer.
        let sourceBassRelease = outgoing.mean(sourceHandoff - 2 * outgoing.bar, sourceHandoff).bass
            - outgoing.mean(sourceHandoff, sourceHandoff + 2 * outgoing.bar).bass
        guard arrival > 0.12 || sourceBassRelease > 0.15 else { return result }
        switch character(genre: incomingGenre, audio: track) {
        case .vocalHouse: result.genrePreference = opening.voice < 0.2 && bars <= 32 ? 0.035 : 0
        case .percussion:
            let source = outgoing.mean(start, sourceEnd)
            result.genrePreference = character(genre: outgoingGenre, audio: source) == .percussion && bars >= 32 ? 0.035 : 0
        case .melodic: result.genrePreference = arrival > 0.18 && opening.voice < 0.2 ? 0.03 : 0
        case .sparse: result.genrePreference = opening.density < 0.5 && intent != .doubleHeat ? 0.025 : 0
        case .unknown: break
        }
        return result
    }
}
