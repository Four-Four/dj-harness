// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Cool changes the arrangement, not the fader calibration. Read the shared
/// breathing space separately from the groove that returns afterward. All
/// measurements are source descriptors; no live DSP, decoding or cache writes.
enum CoolMixPolicy {
    struct Window: Sendable {
        let level: Double
        let vocal: Double
    }

    struct Moment: Sendable {
        let time: Double
        let space: Window
        let reference: Double
        let landing: Double
        let landingTime: Double
        let recovery: Double
    }

    struct Assessment: Sendable {
        let outgoing: Moment
        let incoming: Moment
        let spaceFit: Double
        let directionFit: Double
        var energyDelta: Double { incoming.landing - outgoing.reference }
        var scoreAdjustment: Double { spaceFit * 0.24 - (1 - spaceFit) * 0.10 }
        var narrativeFit: Double { spaceFit * 0.70 + directionFit * 0.30 }
        var diagnostic: String {
            String(format: "cool-space out=%.3f in=%.3f fit=%.3f groove=%.3f landing=%.3f at=%.1f delta=%+.3f",
                outgoing.space.level, incoming.space.level, spaceFit, outgoing.reference,
                incoming.landing, incoming.landingTime, energyDelta)
        }
    }

    struct Timeline: Sendable {
        let audio: TrackAudioIntelligence
        let bar: Double
        let duration: Double

        init?(audio: TrackAudioIntelligence?, bpm: Double?) {
            guard let audio, let bpm, bpm.isFinite, (30...300).contains(bpm),
                  let duration = audio.phrases.last?.end,
                  duration.isFinite, duration > 0, duration <= 7_200 else { return nil }
            self.audio = audio
            self.bar = 240 / bpm
            self.duration = duration
        }

        /// Four independent bar samples prevent a one-beat fill/silent edit
        /// from masquerading as somewhere to perform a whole bass handoff.
        func window(at time: Double) -> Window? {
            guard time.isFinite, time >= 0, time + bar * 4 <= duration + 0.001 else { return nil }
            var level = 0.0, vocal = 0.0
            for index in 0..<4 {
                let point = time + (Double(index) + 0.5) * bar
                let snapshot: MagicMixHeatSnapshot
                let voice: Double
                if let frame = audio.transitionFrame(at: point) {
                    snapshot = .init(energy: frame.energy, rhythmicDensity: frame.rhythmicDensity,
                        bassWeight: frame.bassWeight, brightness: frame.brightness,
                        loudnessDBFS: frame.loudnessDBFS, spectralFluxDBFS: frame.spectralFluxDBFS)
                    voice = frame.vocalPresence
                } else if let phrase = audio.phrase(at: point) {
                    snapshot = .init(energy: phrase.energy, rhythmicDensity: phrase.rhythmicDensity,
                        bassWeight: phrase.bassWeight, brightness: phrase.brightness,
                        loudnessDBFS: phrase.loudnessDBFS, spectralFluxDBFS: phrase.spectralFluxDBFS)
                    voice = phrase.vocalScore
                } else { return nil }
                let value = MagicMixAutomationMath.heatIntensity(snapshot)
                guard value.isFinite, voice.isFinite else { return nil }
                level += value
                vocal += min(max(voice, 0), 1)
            }
            return Window(level: level / 4, vocal: vocal / 4)
        }

        /// Typical stronger four-bar passages in the preceding 64 bars, not
        /// the quiet handoff sample or a single loud transient. At an intro,
        /// use the upcoming arrangement until a meaningful history exists.
        func reference(at time: Double) -> Double {
            guard time.isFinite else { return 0.5 }
            let end = min(max(time, bar * 32), duration)
            let start = max(0, end - bar * 64)
            var levels: [Double] = []
            for index in 0..<16 {
                let point = start + Double(index) * bar * 4
                guard point + bar * 4 <= end + 0.001 else { break }
                if let sample = window(at: point) { levels.append(sample.level) }
            }
            levels.sort()
            guard !levels.isEmpty else { return window(at: max(0, min(time, duration - bar * 4)))?.level ?? 0.5 }
            return levels[min(Int(Double(levels.count - 1) * 0.75), levels.count - 1)]
        }

        func moment(at time: Double) -> Moment? {
            guard let space = window(at: time) else { return nil }
            // Follow through a 16/24/32-bar breakdown into its return, rather
            // than compare only the first two (possibly quiet) phrase labels.
            // Include the current space so an unrecovered fade is not scored
            // as an infinitely good cool-down.
            var landing = space.level, landingTime = time
            for index in 1...12 {
                let point = time + Double(index) * bar * 4
                guard let next = window(at: point) else { break }
                if next.level > landing { landing = next.level; landingTime = point }
            }
            // A long labelled breakdown can exceed that local horizon. Peek
            // at its first return as well, without adding any live waiting or
            // scanning every later peak in the record.
            if let arrival = audio.phrases.first(where: {
                $0.start >= time + bar * 4 && $0.start <= time + bar * 96
                    && ($0.kind == .drop || $0.kind == .chorus)
            }) {
                for point in [arrival.start, arrival.start + bar * 4] {
                    if let next = window(at: point), next.level > landing {
                        landing = next.level; landingTime = point
                    }
                }
            }
            return Moment(time: time, space: space, reference: reference(at: time),
                landing: landing, landingTime: landingTime, recovery: max(landing - space.level, 0))
        }

        /// A few measured pockets inside long, coarsely labelled sections can
        /// compete too. This is bounded evidence, not another beat/phrase grid.
        func pocketTimes() -> [Double] {
            var candidates: [(time: Double, fit: Double)] = []
            for phrase in audio.phrases {
                let reference = self.reference(at: phrase.start)
                for bars in [0.0, 4, 8, 16] {
                    let time = phrase.start + bars * bar
                    guard time + bar * 4 <= phrase.end, let point = window(at: time) else { continue }
                    let relief = reference - point.level
                    guard relief >= 0.06, point.level >= 0.10, point.vocal < 0.55 else { continue }
                    candidates.append((time, relief * (1 - point.vocal)))
                }
            }
            candidates.sort { $0.fit == $1.fit ? $0.time < $1.time : $0.fit > $1.fit }
            var result: [Double] = []
            for candidate in candidates where !result.contains(where: { abs($0 - candidate.time) < bar * 4 }) {
                result.append(candidate.time)
                if result.count == 12 { break }
            }
            return result.sorted()
        }

        /// Bounded shortlist evidence. Do not choose a track just because its
        /// intro is quiet: score the louder sustained passage beyond the entry.
        /// The paired planner will decide whether both records have matching room.
        func selectionWindow() -> (level: Double, momentum: Double, structuralBonus: Double) {
            let candidates = audio.phrases.filter {
                $0.start <= duration * 0.65 && $0.start + bar * 20 < duration && $0.kind != .outro
            }.sorted { $0.energy == $1.energy ? $0.start < $1.start : $0.energy < $1.energy }
                .prefix(12).compactMap { moment(at: $0.start) }
            guard let best = candidates.min(by: { $0.landing < $1.landing }) else {
                return (reference(at: 0), 0, 0)
            }
            return (best.landing, best.recovery, min(best.recovery, 0.10))
        }
    }

    static func assess(outgoing: Moment, incoming: Moment) -> Assessment {
        func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
        let outgoingRelief = clamp((outgoing.reference - outgoing.space.level) / 0.16)
        let incomingRelief = clamp((max(incoming.reference, incoming.landing) - incoming.space.level) / 0.16)
        let sharedRelief = min(outgoingRelief, incomingRelief)
        let match = exp(-abs(outgoing.space.level - incoming.space.level) / 0.14)
        let audibleRoom = clamp((min(outgoing.space.level, incoming.space.level) - 0.08) / 0.12)
        let vocalSpace = 1 - max(outgoing.space.vocal, incoming.space.vocal)
        // A calmer groove still needs to return. Permit a uniformly relaxed
        // record, but prefer an actual breath -> arrival over a dying outro.
        let arrival = 0.45 + clamp(incoming.recovery / 0.12) * 0.55
        let spaceFit = clamp((sharedRelief * 0.58 + match * 0.22 + vocalSpace * 0.20)
            * audibleRoom * arrival)
        let drop = outgoing.reference - incoming.landing
        let direction = clamp((drop + 0.02) / 0.10)
            * exp(-max(drop - 0.18, 0) / 0.12)
        return Assessment(outgoing: outgoing, incoming: incoming, spaceFit: spaceFit, directionFit: direction)
    }

    static func assess(outgoing: Timeline?, at outgoingTime: Double,
                       incoming: Timeline?, at incomingTime: Double) -> Assessment? {
        guard let source = outgoing?.moment(at: outgoingTime),
              let destination = incoming?.moment(at: incomingTime) else { return nil }
        return assess(outgoing: source, incoming: destination)
    }
}
