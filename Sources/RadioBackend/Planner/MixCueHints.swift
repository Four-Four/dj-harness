// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

enum MixCueRole: String, Sendable {
    case unspecified, entry, exit, drop, build, breakdown, vocal, loop
}

/// Metadata evidence only. A cue never changes the analyzed grid, phrase
/// label, vocal measurement, or the location of the user's performance pad.
struct MixCueHint: Sendable {
    let time: TimeInterval
    let strength: Double
    let role: MixCueRole
    let isSavedLoop: Bool

    func bonus(incoming: Bool) -> Double {
        let relevance: Double = switch role {
        case .entry: incoming ? 1 : 0.15
        case .exit: incoming ? 0.15 : 1
        case .drop, .build: incoming ? 0.85 : 0.45
        case .breakdown, .loop: incoming ? 0.55 : 0.85
        case .vocal: 0.25 // Locate a boundary, never imply vocal safety.
        case .unspecified: 0.5
        }
        return min(max(strength, 0), 1) * relevance * 0.06
    }
}

enum MixCueHints {
    static func make(
        hotCues: [DeckHotCue], memoryCues: [DeckMemoryCue],
        duration: TimeInterval, bpm: Double, downbeatOffset: TimeInterval,
        grid: BeatGridMap? = nil
    ) -> [MixCueHint] {
        guard duration.isFinite, duration > 0, bpm.isFinite, bpm > 0,
              downbeatOffset.isFinite else { return [] }
        let beat = 60 / bpm
        var hints: [MixCueHint] = []
        func append(time: Double, end: Double?, name: String, memory: Bool) {
            guard time.isFinite, time >= 0, time < duration else { return }
            let role = role(for: name)
            let loopEnd = end.flatMap { $0.isFinite && $0 > time && $0 <= duration ? $0 : nil }
            let semantic = role != .unspecified
            // Color and pad order do not identify human-authored cues. Even
            // named cues can be automatic, so their contribution is bounded.
            let strength = semantic ? 0.72 : (isGeneric(name) ? 0.12 : 0.32)
            func add(_ rawTime: Double, role: MixCueRole, strength: Double) {
                let snapped: Double
                if let grid, grid.isUsable {
                    snapped = grid.alignedBarTime(near: rawTime, rule: .toNearestOrAwayFromZero)
                } else {
                    snapped = downbeatOffset + ((rawTime - downbeatOffset) / (beat * 4)).rounded() * beat * 4
                }
                guard snapped.isFinite, snapped >= 0, snapped < duration else { return }
                let agreement = 1 - min(abs(snapped - rawTime) / (beat * 2), 1) * 0.5
                hints.append(MixCueHint(
                    time: snapped, strength: strength * agreement, role: role,
                    isSavedLoop: loopEnd != nil
                ))
            }
            add(time, role: loopEnd != nil && !semantic ? .loop : role,
                strength: max(strength, loopEnd != nil ? 0.60 : (memory ? 0.16 : 0)))
            // A saved loop's end is useful exit evidence too; the planner
            // still auditions its own choreography, not this loop's playback.
            if let loopEnd { add(loopEnd, role: .exit, strength: 0.52) }
        }
        for cue in hotCues.prefix(64) where (0..<16).contains(cue.slot) {
            append(time: cue.time, end: cue.endTime, name: cue.name, memory: false)
        }
        for cue in memoryCues.prefix(256) {
            append(time: cue.time, end: cue.endTime, name: cue.name, memory: true)
        }
        // Duplicate memory/hot cues and regularly spaced auto markers are
        // correlated evidence: retain the strongest at each bar, never sum.
        hints.sort {
            if $0.strength != $1.strength { return $0.strength > $1.strength }
            if $0.isSavedLoop != $1.isSavedLoop { return $0.isSavedLoop }
            if $0.time != $1.time { return $0.time < $1.time }
            return $0.role.rawValue < $1.role.rawValue
        }
        var unique: [MixCueHint] = []
        for hint in hints where !unique.contains(where: { abs($0.time - hint.time) < beat * 0.5 }) {
            unique.append(hint)
            if unique.count == 32 { break }
        }
        return unique.sorted { $0.time < $1.time }
    }

    static func bonus(at time: Double, hints: [MixCueHint], beat: Double, incoming: Bool) -> Double {
        hints.filter { abs($0.time - time) <= beat * 0.55 }
            .map { $0.bonus(incoming: incoming) }.max() ?? 0
    }

    static func entryTimes(hints: [MixCueHint], sourceDuration: Double, handoff: Double, maximum: Double) -> [Double] {
        hints.filter { $0.role != .exit }.flatMap { hint in
            // INTRO/MIX IN describes the entry itself; a DROP can instead
            // describe where leadership changes after the layered approach.
            hint.role == .entry ? [hint.time] : [hint.time, hint.time - sourceDuration * handoff]
        }.filter { $0.isFinite && $0 >= 0 && $0 <= maximum }
    }

    private static func words(_ name: String) -> [String] {
        String(name.prefix(256)).uppercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    static func role(for name: String) -> MixCueRole {
        let words = words(name)
        let tokens = Set(words)
        if tokens.contains("OUTRO") || words.first == "OUT"
            || zip(words, words.dropFirst()).contains(where: { $0 == "MIX" && $1 == "OUT" }) { return .exit }
        if tokens.contains("INTRO") || words.first == "IN"
            || zip(words, words.dropFirst()).contains(where: { $0 == "MIX" && $1 == "IN" }) { return .entry }
        if tokens.contains("DROP") { return .drop }
        if tokens.contains("BREAKDOWN") || tokens.contains("BREAK") { return .breakdown }
        if tokens.contains("BUILD") || tokens.contains("BUILDUP") { return .build }
        if tokens.contains("VOCAL") || tokens.contains("VOCALS") || tokens.contains("ACAPELLA") { return .vocal }
        if tokens.contains("LOOP") { return .loop }
        return .unspecified
    }

    private static func isGeneric(_ name: String) -> Bool {
        words(name).allSatisfy {
            ["HOT", "CUE", "MEMORY", "AUTO", "POINT", "MARKER"].contains($0)
                || ($0.count == 1 && $0.first!.isLetter) || Int($0) != nil
        }
    }
}

struct MixStructureBoundary: Sendable {
    let time: TimeInterval
    let approach: PhraseAudioIntelligence
    let before: PhraseAudioIntelligence
    let after: PhraseAudioIntelligence
    let sustain: PhraseAudioIntelligence
    let salience: Double
    var cue: MixCueHint? = nil
    /// Measured completion/release within a labelled section, not a new label.
    var exitOpportunity: Double = 0
}

enum MixCuePlanner {
    static func boundaries(
        in intelligence: TrackAudioIntelligence, hints: [MixCueHint], beat: Double
    ) -> [MixStructureBoundary] {
        guard beat.isFinite, beat > 0 else { return [] }
        let phrases = intelligence.phrases
        var result: [MixStructureBoundary] = []
        if phrases.count > 1 {
            for index in 1..<phrases.count {
                let before = phrases[index - 1]
                let after = phrases[index]
                let salience = contrast(before, after)
                guard salience >= 0.16 || after.kind == .drop || after.kind == .outro else { continue }
                result.append(MixStructureBoundary(
                    time: after.start, approach: phrases[max(index - 2, 0)],
                    before: before, after: after,
                    sustain: phrases[min(index + 1, phrases.count - 1)], salience: salience
                ))
            }
        }
        let audioBoundaryCount = result.count
        var additions = 0
        for hint in hints.sorted(by: { $0.strength > $1.strength }) {
            if let index = result.indices.min(by: {
                abs(result[$0].time - hint.time) < abs(result[$1].time - hint.time)
            }), abs(result[index].time - hint.time) <= beat * 0.55 {
                if hint.strength > (result[index].cue?.strength ?? 0) { result[index].cue = hint }
                continue
            }
            // Bound extra pair-search work. Unnamed auto markers alone cannot
            // manufacture structural changes, but local measured novelty can.
            guard additions < 12,
                  let before = profile(intelligence, at: hint.time - beat * 2),
                  let after = profile(intelligence, at: hint.time + beat * 2) else { continue }
            let salience = contrast(before, after)
            guard hint.strength >= 0.30 || salience >= 0.16 else { continue }
            result.append(MixStructureBoundary(
                time: hint.time,
                approach: profile(intelligence, at: max(hint.time - beat * 32, 0)) ?? before,
                before: before, after: after,
                sustain: profile(intelligence, at: hint.time + beat * 32) ?? after,
                salience: salience, cue: hint
            ))
            additions += 1
        }
        // Preserve exactly the existing analysis-only order and fields when
        // no hints are present. Cue support is scored separately, not smuggled
        // into measured salience or the analyzer's confidence.
        if result.count > audioBoundaryCount { result.sort { $0.time < $1.time } }
        return result
    }

    private static func contrast(_ before: PhraseAudioIntelligence, _ after: PhraseAudioIntelligence) -> Double {
        min(abs(after.energy - before.energy) * 1.8
            + abs(after.bassWeight - before.bassWeight) * 0.75
            + abs(after.brightness - before.brightness) * 0.42
            + abs(after.rhythmicDensity - before.rhythmicDensity) * 0.62
            + (before.kind == after.kind ? 0 : 0.24), 1)
    }

    private static func profile(_ audio: TrackAudioIntelligence, at time: Double) -> PhraseAudioIntelligence? {
        guard let phrase = audio.phrase(at: time) else { return nil }
        guard let frame = audio.transitionFrame(at: time) else { return phrase }
        return PhraseAudioIntelligence(
            start: frame.start, end: frame.end, kind: phrase.kind,
            energy: frame.energy, bassWeight: frame.bassWeight,
            brightness: frame.brightness, rhythmicDensity: frame.rhythmicDensity,
            embedding: phrase.embedding, vocalPresence: frame.vocalPresence,
            loudnessDBFS: frame.loudnessDBFS, spectralFluxDBFS: frame.spectralFluxDBFS
        )
    }
}
