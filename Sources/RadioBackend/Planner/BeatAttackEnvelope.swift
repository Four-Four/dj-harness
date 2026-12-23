// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Envelope novelty at attack times, rather than the individual oscillations
/// of a sustained bass note. At 1 kHz the old four-sample floor differentiated
/// the carrier itself: a repeatable kick-tail cycle could win the whole-track
/// phase vote 130–180 ms after the actual attack.
enum BeatAttackEnvelope {
    static func make(energy: [Float], sampleRate: Double) -> [Float] {
        guard sampleRate.isFinite, (50...48_000).contains(sampleRate), energy.count > 8 else {
            return Array(repeating: 0, count: energy.count)
        }
        let radius = max(1, Int((sampleRate * 0.012).rounded()))
        let difference = max(1, Int((sampleRate * 0.006).rounded()))
        let input = energy.map { $0.isFinite ? max($0, 0) : 0 }
        // Two centred box filters form a triangular smoother. Prefix sums
        // keep this O(N) at both the decoded and cached waveform resolutions.
        // Centring the derivative too avoids adding a causal filter delay to
        // the beat timestamps. Audio samples are never filtered by this code.
        func smooth(_ values: [Float]) -> [Float] {
            var prefix = [Double](repeating: 0, count: values.count + 1)
            for i in values.indices { prefix[i + 1] = prefix[i] + Double(values[i]) }
            return values.indices.map { i in
                let first = max(i - radius, 0), end = min(i + radius + 1, values.count)
                return Float((prefix[end] - prefix[first]) / Double(end - first))
            }
        }
        let filtered = smooth(smooth(input))
        var result = [Float](repeating: 0, count: input.count)
        let edge = radius * 2 + difference
        guard edge < input.count - edge else { return result }
        for i in edge..<(input.count - edge) {
            result[i] = max(filtered[i + difference] - filtered[i - difference], 0)
        }
        let peak = result.max() ?? 0
        if peak > 1e-9 { for i in result.indices { result[i] /= peak } }
        return result
    }
}
