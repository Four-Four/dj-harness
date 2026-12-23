// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Musical preferences are a ranking layer, never a reason to discard the
/// last safe successor at EOF. All durations here are audible wall seconds.
enum MixQualityPolicy {
    static let defaultTrackSeconds = 240.0
    /// Saved 60/90-second targets from earlier builds snap up to the 2:00 floor.
    static let trackTimeOptions: [Double] = Array(stride(from: 120, through: 360, by: 15))
    static func trackSeconds(_ value: Double) -> Double {
        guard value.isFinite else { return defaultTrackSeconds }
        return trackTimeOptions.min { abs($0 - value) < abs($1 - value) } ?? defaultTrackSeconds
    }
    static func minimumSoloSeconds(average: Double) -> Double {
        if trackSeconds(average) < 120 { return trackSeconds(average) * 0.25 }
        return min(max(trackSeconds(average) * 0.28, 40), 80)
    }
    static func allowsEntrance(bars: Int, bpm: Double, average: Double) -> Bool {
        guard bpm > 0 else { return false }
        let entrance = Double(bars * 4) * 60 / bpm
        let shortestExit = 16 * 4 * 60 / bpm
        return entrance + minimumSoloSeconds(average: average) + shortestExit
            <= trackSeconds(average) + MixCadencePolicy.window(average: average, beatSeconds: 60 / bpm).late
    }
    static func repetitionPenalty(style: MagicMixStyle, recent: [MagicMixStyle]) -> Double {
        let window = recent.suffix(4)
        let archetype = style.transitionArchetype
        let sameTechnique = window.filter { $0.transitionArchetype == archetype }.count
        let sameStyle = window.filter { $0 == style }.count
        return Double(sameTechnique) * 0.065
            + Double(sameStyle) * 0.025
            + (window.last?.transitionArchetype == archetype ? 0.09 : 0)
    }
    /// Cool uses the *hotter* of the two following phrases, the exact mirror
    /// of Heat's conservative minimum. A breakdown after a hot entry no longer
    /// masquerades as a consistently cooler successor.
    static func energyDelta(outgoing: MagicMixHeatSnapshot, incoming: MagicMixHeatSnapshot,
                            following: MagicMixHeatSnapshot, intent: MagicMixEnergy) -> Double {
        let source = MagicMixAutomationMath.heatIntensity(outgoing)
        let first = MagicMixAutomationMath.heatIntensity(incoming)
        let next = MagicMixAutomationMath.heatIntensity(following)
        switch intent {
        case .heat, .doubleHeat: return min(first, next) + max(next - first, 0) * 0.22 - max(first - next, 0) * 0.48 - source
        case .cool: return max(first, next) - max(first - next, 0) * 0.22 + max(next - first, 0) * 0.48 - source
        case .neutral:
            // The transition-end section is what remains after the source is
            // gone. A hot handoff must not average away a weak takeover.
            return min(first, next) + max(next - first, 0) * 0.15 - source
        }
    }

    /// Admission guard for the exact incoming section left on air when the
    /// transition ends. Cool is allowed to step down by definition. Neutral
    /// and heating plans must not hide a post-handoff collapse inside an
    /// average of an earlier, stronger phrase.
    static func handoffEnergyRejection(outgoing: MagicMixHeatSnapshot,
                                       incomingEnd: MagicMixHeatSnapshot,
                                       intent: MagicMixEnergy) -> String? {
        guard intent != .cool else { return nil }
        let source = MagicMixAutomationMath.heatIntensity(outgoing)
        let destination = MagicMixAutomationMath.heatIntensity(incomingEnd)
        let delta = destination - source
        let floor: Double = switch intent {
        case .neutral: -0.10
        case .heat: -0.03
        case .doubleHeat: 0
        case .cool: -.infinity
        }
        guard delta >= floor else {
            return String(format:
                "handoff-energy gate: transition-end section changes intensity by %+.3f; %@ requires at least %+.2f",
                delta, intent.rawValue, floor)
        }
        return nil
    }

    /// A clearly wrong-way successor must lose to a comparably safe one.
    /// Keep it available for sparse pools and end-of-track continuity.
    static func directionReversalPenalty(delta: Double, intent: MagicMixEnergy) -> Double {
        guard delta.isFinite else { return 0.25 }
        let wrong = intent == .cool ? delta : intent.isHeating ? -delta : 0
        return min(max(wrong - 0.03, 0) * 1.8, 0.25)
    }

    /// Placement preference only; don't raise the raw viability threshold or
    /// compensate with gain. Ordinary Heat does not receive this extra bonus.
    static func doubleHeatPlacementBonus(delta: Double, intent: MagicMixEnergy) -> Double {
        guard intent == .doubleHeat else { return 0 }
        return min(max(delta, -0.10), 0.20) * 0.60
    }
}
