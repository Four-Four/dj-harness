// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Average playtime is a pacing preference, not a cue point. All values here
/// are audible wall seconds; callers explicitly convert to/from source time.
/// Sharing this policy with the incoming exit reservation prevents look-ahead
/// from rejecting an entry that the actual musical planner would accept.
enum MixCadencePolicy {
    struct Window {
        let early: Double
        let late: Double
    }

    static func window(average: Double, beatSeconds: Double) -> Window {
        let average = MixQualityPolicy.trackSeconds(average)
        let beat = beatSeconds.isFinite ? min(max(beatSeconds, 0.2), 1.5) : 0.5
        // Up to one 16-bar phrase early or two late, with absolute and
        // proportional caps. A 60-second setting still means a brisk set;
        // a 2-minute target cannot turn into a search for a 6-minute outro.
        return .init(early: min(beat * 64, 30, average * 0.25),
                     late: min(beat * 128, 60, average / 3))
    }

    /// Best-choice only: a record started at (or near) its intro has already
    /// been heard from the top, so it should not also run to its outro. Wall
    /// seconds are converted to source seconds with the deck's playback rate.
    struct IntroEntryCap: Equatable, Sendable {
        /// Source seconds. Completions inside [preferredAfter, latest] are the
        /// musically acceptable exits that arm the cap.
        let preferredAfter: Double
        let latest: Double
        func accepts(completion: Double) -> Bool { completion >= preferredAfter && completion <= latest }
    }
    static let introEntrySeconds = 20.0
    static let introEntryPreferredPlaytime = 150.0
    static let introEntryPlaytimeCap = 180.0

    static func introEntryCap(enteredAt: Double?, currentTime: Double, rate: Double) -> IntroEntryCap? {
        guard let enteredAt, enteredAt.isFinite, enteredAt >= 0, enteredAt < introEntrySeconds,
              rate.isFinite, rate > 0, currentTime.isFinite else { return nil }
        let latest = enteredAt + introEntryPlaytimeCap * rate
        guard currentTime <= latest else { return nil }
        return IntroEntryCap(preferredAfter: enteredAt + introEntryPreferredPlaytime * rate, latest: latest)
    }

    /// Small near the target, rising smoothly toward the outer window. A
    /// quieter vocal pocket / better grid fit can outweigh tens of seconds,
    /// but two equally good placements still prefer the nearer one.
    static func penalty(deviation: Double, beatSeconds: Double) -> Double {
        guard deviation.isFinite, beatSeconds.isFinite, beatSeconds > 0 else { return 1 }
        let distance = abs(deviation)
        let phrase = max(beatSeconds * 64, 12)
        let soft = min(beatSeconds * 16, 8)
        return min(0.07, pow(max(distance - soft, 0) / phrase, 1.35) * 0.025
                   + distance / phrase * 0.002)
    }
}
