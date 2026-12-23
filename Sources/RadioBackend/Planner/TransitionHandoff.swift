// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Musical exchange and outgoing-source lifetime are separate. Ordinary blends
/// keep both transports running through their envelopes; Echo Cut and Drop
/// Switch stop feeding audio at the exchange but leave the delay alive. PCM, descriptors and the
/// live conductor all consume this same rule from the final, compacted plan.
struct TransitionHandoff: Sendable {

    /// One second of wall-time headroom for ordinary blends. This avoids
    /// racing the source-file completion callback at the planned final frame.
    static func sourceEndMargin(rate: Double) -> TimeInterval {
        rate.isFinite && rate > 0 ? rate : 1
    }
    enum SourceAction: Sendable { case effectTail, pause }
    let fraction: Double
    let sourceAction: SourceAction?
    let brakeStart: Double?
    var sourceCutProgress: Double? { sourceAction == nil ? nil : fraction }

    init(plan: TransitionEnvelope.TransitionPlan) {
        fraction = plan.bassHandoff
        if plan.isEmergency { sourceAction = nil; brakeStart = nil; return }
        switch plan.style {
        case .echoCut, .dropSwitch: sourceAction = .effectTail
        case .brake, .backspin: sourceAction = .pause
        default: sourceAction = nil
        }
        brakeStart = plan.style == .brake ? fraction - 1 / Double(max(plan.bars, 1)) / 4 : nil
    }

    func sourceHasStopped(at progress: Double) -> Bool {
        sourceCutProgress.map { progress >= $0 } ?? false
    }

    /// Bars `MagicMixAutomationMath.transitionExitWindow` reserves after the
    /// release for the incoming's solo (`retainsSourceTail` mirrors the
    /// envelope's blend/loop/echo rule). The performance profile subtracts
    /// this so hold + exit fit in front of it.
    static func soloReserveBars(style: MagicMixStyle, bars: Int) -> Double {
        let retainsSourceTail = [MagicMixStyle.invisibleBlend, .layeredBlend, .technoLayer, .mosaic, .loopOut, .echoOut]
            .contains(style)
        return retainsSourceTail ? 0.25 : (max(bars, 1) >= 32 ? 2.0 : 1.0)
    }

    /// Default structural shape. Event-led search may supply a measured 2/3
    /// handoff; the final plan's fraction remains authoritative in every path.
    /// Fallback search uses the style preference below instead.
    static let structuralFraction = 0.75

    static func fallbackFraction(style: MagicMixStyle, bars: Int, energy: MagicMixEnergy) -> Double {
        let proposed: Double = switch style {
        case .invisibleBlend, .mosaic, .dropSwitch, .loopOut, .echoCut, .brake, .backspin, .technoLayer: 0.75
        case .echoOut, .filterDissolve, .layeredBlend: 0.625
        case .bassSwap: energy.isHeating ? 0.50 : 0.625
        }
        return alignedFraction(proposed: bars == 64 ? max(proposed, structuralFraction) : proposed, bars: bars)
    }

    /// Long overlaps hand over on an eight-bar phrase, but a proposal that
    /// already sits on a four-bar boundary (0.625 at 32 bars is bar 20) keeps
    /// it: `.rounded()` on 2.5 phrases pushed every 0.625 request to 0.75.
    static func alignedFraction(proposed: Double, bars: Int) -> Double {
        let count = Double(max(bars, 1))
        let fineBars = (proposed * count / 4).rounded() * 4
        let alignedBars: Double
        if bars >= 32, abs(fineBars / count - proposed) > 0.0001 {
            alignedBars = (proposed * count / 8).rounded() * 8
        } else {
            alignedBars = fineBars
        }
        return min(max(alignedBars / count, 0.5), structuralFraction)
    }
}
