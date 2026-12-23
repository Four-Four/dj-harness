// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Intended source transport for a 4 → 2 → 1 beat Loop Out. This is separate
/// from EQ automation: replaying a linear file excerpt cannot audition a loop.
/// Scheduling latency and native time-stretch still require the native probe.
struct AuditionLoopSequence: Sendable, Equatable {
    let bars: Int
    let handoff: Double
    let beatSeconds: Double

    func sourceTime(at elapsed: Double) -> Double {
        guard (4...64).contains(bars), beatSeconds.isFinite, beatSeconds > 0.01,
              handoff.isFinite, (0...1).contains(handoff), elapsed.isFinite, elapsed >= 0 else { return elapsed }
        let beat = elapsed / beatSeconds
        let handoffBeat = handoff * Double(bars * 4)
        let capture = floor(max(handoffBeat - 16, 0) / 4) * 4
        // First four-beat replacement enters on the next bar. Shorter
        // replacements enter on the next beat; the captured IN stays fixed.
        let commands = [(capture + 4, 4.0), (floor(max(handoffBeat - 8, 0)) + 1, 2.0),
                        (floor(max(handoffBeat - 4, 0)) + 1, 1.0)]
        guard let active = commands.last(where: { beat >= $0.0 }) else { return elapsed }
        let offset = beat - active.0
        return (capture + offset - floor(offset / active.1) * active.1) * beatSeconds
    }
}
