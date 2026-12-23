// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// One prepared voice timeline shared by placement, descriptor/PCM envelopes
/// and the live stem conductor. Regions are seconds on the outgoing source
/// clock relative to transition start, not averages over a whole phrase.
struct VocalMixArrangement: Sendable {
    let outgoing: [VocalWaveformRegion]
    let incoming: [VocalWaveformRegion]
    let duration: Double
    let beat: Double
    let transfer: Double
    var needsVocalSeparation: Bool {
        Self.conflict(outgoing: outgoing, incoming: incoming, handoff: transfer * duration, beat: beat).seconds > 0.25
    }

    static func regions(_ audio: TrackAudioIntelligence?) -> [VocalWaveformRegion] {
        if let fine = audio?.vocalRegions { return fine }
        return audio?.transitionFrames?.filter { $0.vocalPresence >= 0.48 }
            .map { .init(start: $0.start, end: $0.end) } ?? []
    }

    /// Only measured gaps of at least four bars can suggest another mix
    /// landmark. Bound the extra search work; these are hints, not safe-mix
    /// guarantees, and they never overwrite the track's structure labels.
    static func quietGaps(audio: TrackAudioIntelligence, duration: Double, beat: Double) -> [VocalWaveformRegion] {
        guard let voice = audio.vocalRegions, !voice.isEmpty, duration.isFinite,
              duration > 0, beat.isFinite, beat > 0 else { return [] }
        var gaps: [VocalWaveformRegion] = [], end = 0.0
        for region in voice {
            if region.start - end >= beat * 20 { gaps.append(.init(start: end + beat * 0.5, end: region.start)) }
            end = region.end
        }
        if duration - end >= beat * 20 { gaps.append(.init(start: end + beat * 0.5, end: duration)) }
        return Array(gaps.sorted {
            let a = $0.end - $0.start, b = $1.end - $1.start
            return a == b ? $0.start < $1.start : a > b
        }.prefix(12)).sorted { $0.start < $1.start }
    }

    static func relative(_ regions: [VocalWaveformRegion], start: Double, rate: Double, duration: Double) -> [VocalWaveformRegion] {
        guard rate.isFinite, rate > 0, duration.isFinite, duration > 0 else { return [] }
        var result: [VocalWaveformRegion] = []
        for region in regions where region.start.isFinite && region.end.isFinite && region.end > region.start {
            let lower = max((region.start - start) / rate, 0), upper = min((region.end - start) / rate, duration)
            guard upper > lower else { continue }
            if let last = result.last, lower <= last.end + 0.25 {
                result[result.count - 1] = .init(start: last.start, end: max(last.end, upper))
            } else { result.append(.init(start: lower, end: upper)) }
        }
        return result
    }

    static func make(plan: TransitionEnvelope.TransitionPlan, outgoing: TrackAudioIntelligence?,
                     incoming: TrackAudioIntelligence?, bpm: Double, incomingBPM: Double) -> Self? {
        guard outgoing != nil || incoming != nil,
              !plan.isEmergency, ![.echoCut, .backspin, .brake, .dropSwitch].contains(plan.style),
              (1...128).contains(plan.bars), plan.bassHandoff.isFinite, (0...1).contains(plan.bassHandoff),
              bpm.isFinite, incomingBPM.isFinite, bpm > 0, incomingBPM > 0 else { return nil }
        let beat = 60 / bpm, duration = Double(plan.bars * 4) * beat
        var source = relative(regions(outgoing), start: plan.startTime, rate: 1, duration: duration)
        if plan.style == .loopOut, let outgoing {
            let sequence = AuditionLoopSequence(bars: plan.bars, handoff: plan.bassHandoff, beatSeconds: beat)
            let step = min(beat / 2, 0.25), count = Int(ceil(duration / step))
            let sampled = (0..<count).compactMap { i -> VocalWaveformRegion? in
                let start = Double(i) * step, end = min(start + step, duration)
                let sourceTime = plan.startTime + sequence.sourceTime(at: (start + end) / 2)
                return outgoing.vocalEvidence(at: sourceTime) >= 0.48 ? .init(start: start, end: end) : nil
            }
            source = relative(sampled, start: 0, rate: 1, duration: duration)
        }
        let destination = relative(regions(incoming), start: plan.incomingEntryTime, rate: bpm / incomingBPM, duration: duration)
        let handoff = plan.bassHandoff * duration
        // Search up to eight bars before the bass exchange. If neither voice
        // has a clean boundary, the shared musical gate rejects this location
        // instead of disguising a cut line with stronger EQ.
        let earliest = max(handoff - beat * 32, 0)
        let candidates = [handoff] + (source.map { $0.end + beat * 0.5 }
            + destination.map { max($0.start - beat * 0.5, 0) })
            .filter { $0 >= earliest && $0 <= handoff }
        func cost(_ time: Double) -> Double {
            let cuttingLine = source.contains { time > $0.start && time < $0.end } ? 2.0 : 0
            let enteringMidLine = destination.contains { time > $0.start + beat && time < $0.end } ? 0.5 : 0
            return cuttingLine + enteringMidLine + abs(time - handoff) / max(beat * 32, 1) * 0.35
        }
        let transfer = candidates.min { cost($0) < cost($1) } ?? handoff
        return .init(outgoing: source, incoming: destination, duration: duration, beat: beat, transfer: transfer / duration)
    }

    struct Conflict {
        let seconds: Double
        let longest: Double
        let nearHandoff: Double
        func penalty(duration: Double) -> Double {
            min(1, seconds / max(duration, 1) * 1.1 + min(longest / 8, 1) * 0.35 + min(nearHandoff / 4, 1) * 0.35)
        }
    }

    static func conflict(outgoing: [VocalWaveformRegion], incoming: [VocalWaveformRegion], handoff: Double, beat: Double) -> Conflict {
        var a = 0, b = 0, total = 0.0, longest = 0.0, near = 0.0
        while a < outgoing.count, b < incoming.count {
            let start = max(outgoing[a].start, incoming[b].start), end = min(outgoing[a].end, incoming[b].end)
            if end > start {
                total += end - start; longest = max(longest, end - start)
                near += max(0, min(end, handoff + beat * 4) - max(start, handoff - beat * 4))
            }
            if outgoing[a].end < incoming[b].end { a += 1 } else { b += 1 }
        }
        return .init(seconds: total, longest: longest, nearHandoff: near)
    }

    func presence(_ regions: [VocalWaveformRegion], at time: Double) -> Double {
        var result = 0.0
        for region in regions {
            if region.start > time + beat { break }
            let attack = MagicMixAutomationMath.finesseProgress(time, start: region.start - beat, end: region.start)
            let release = 1 - MagicMixAutomationMath.finesseProgress(time, start: region.end, end: region.end + beat)
            result = max(result, attack * release)
        }
        return result
    }

    /// No fader, bass or filter moves. A small pre-transfer incoming carve is
    /// bounded and released by the handoff; the old track gives up its vocal
    /// range afterwards rather than both full vocals being restored together.
    func shape(progress: Double, source: TransitionEnvelope.DeckControls,
               outgoing proposedOut: DeckAutomationFrame, incoming proposedIn: DeckAutomationFrame)
        -> (outgoing: DeckAutomationFrame, incoming: DeckAutomationFrame) {
        var out = proposedOut, incoming = proposedIn
        let time = progress * duration
        let newVoice = MagicMixAutomationMath.finesseProgress(progress, start: transfer - 2 * beat / duration, end: transfer)
        let outVoice = presence(outgoing, at: time), inVoice = presence(self.incoming, at: time)
        // The voice owner changes once. Broad EQ is only a modest safety net
        // when separated stems aren't ready, never an extended -24 dB mid kill.
        let before = outVoice * inVoice * (1 - newVoice)
        if before > 0 {
            incoming.midEQ = min(incoming.midEQ, Float(-4.5 * before))
            incoming.highEQ = min(incoming.highEQ, Float(-2.5 * before))
        }
        let after = outVoice * inVoice * newVoice
        if after > 0 {
            out.midEQ = min(out.midEQ, source.mid - Float(8 * after))
            out.highEQ = min(out.highEQ, source.high - Float(4 * after))
        }
        return (out, incoming)
    }
}
