// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Penalties concern performed overlap, not a blanket ban on track pairs.
/// Unknown keys provide no evidence; a short cut remains available when a
/// long harmonic blend would expose an incompatible pair.
enum MixOverlapCompatibility {
    static func harmonicPenalty(outgoing: String?, incoming: String?,
                                frames: [MagicMixAuditionFrame], duration: Double) -> Double {
        guard let outgoing, let incoming, let a = CamelotKey(outgoing), let b = CamelotKey(incoming),
              !a.isCompatible(with: b), !frames.isEmpty, duration > 0 else { return 0 }
        // Weight the simultaneous midrange exposure, after fader and EQ.
        // This is a conservative harmonic proxy, not a claim to isolate notes.
        let exposure = frames.reduce(0.0) { sum, frame in
            let a = Double(frame.outgoingGain) * pow(10, Double(frame.outgoingMidDB) / 20)
            let b = Double(frame.incomingGain) * pow(10, Double(frame.incomingMidDB) / 20)
            return sum + min(a, b)
        } / Double(frames.count)
        return min(duration / 60, 1.5) * min(max(exposure, 0), 1) * 0.22
    }
}
