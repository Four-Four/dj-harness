// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// A representative musical level, not the last quiet frame before a drop.
/// Compute once per planning snapshot, never inside placement/sample loops.
enum ProgrammeLevelReference {
    static func level(_ audio: TrackAudioIntelligence?) -> Double? {
        guard let audio else { return nil }
        let values = (audio.transitionFrames ?? []).compactMap { frame -> Double? in
            guard frame.rhythmicDensity >= 0.3, let level = frame.loudnessDBFS,
                  level.isFinite, (-45 ... -1).contains(level) else { return nil }
            return level
        }.sorted()
        if values.count >= 8 { return values[(values.count - 1) * 3 / 5] }
        return audio.loudnessDBFS.flatMap { $0.isFinite && (-45 ... -1).contains($0) ? $0 : nil }
    }

    static func output(level: Double?, gain: Float) -> Double? {
        guard let level, level.isFinite, gain.isFinite, gain >= 0.1 else { return nil }
        return level + 20 * log10(Double(gain))
    }

    /// Match the representative bodies of records. Never amplify a breakdown
    /// based on its temporary low level. A session anchor can correct at most
    /// 2 dB of accumulated drift per handoff; gain/headroom limits still apply.
    static func sourceLevel(programme: Double?, local: Double?, gain: Float, session: Double?) -> Double? {
        guard let body = programme ?? local, body.isFinite else { return nil }
        guard let session, session.isFinite, let current = output(level: body, gain: gain) else { return body }
        return body + min(max(session - current, -2), 2)
    }
}
