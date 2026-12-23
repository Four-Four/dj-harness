// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Style-aware spectral budget shared by descriptor, PCM and live performance.
/// Vocal/texture gestures may shape the arriving layer, but cannot stack deep
/// mid cuts and a high-pass over the isolator or hide its body after handoff.
enum MixAudibilityPolicy {
    static func incoming(
        _ proposed: DeckAutomationFrame,
        progress: Double,
        layerStart: Double,
        bedReached: Double,
        handoff: Double,
        style: MagicMixStyle = .layeredBlend,
        bars: Int = 32
    ) -> DeckAutomationFrame {
        var frame = proposed
        let bar = 1 / Double(max(bars, 1))
        // Gain can reach its background bed quickly, but opening the spectrum
        // over that same short interval creates an audible EQ rush in a long
        // layer. Give the tonal reveal up to six bars while preserving the
        // technique-specific starting contour.
        let spectralBedReached = max(bedReached, min(layerStart + 6 * bar, handoff))
        let spectralBed = MagicMixAutomationMath.finesseProgress(
            progress, start: layerStart, end: spectralBedReached)
        // Preserve each technique's actual spectral identity. The previous
        // common 35/45% compression turned -18/-12, -12/-9 and techno filter
        // contours into almost the same -6/-5/0.34 start state.
        let contour: (midDepth: Float, highDepth: Float, midFloor: Float, highFloor: Float,
                      filterScale: Float) = switch style {
        case .invisibleBlend: (1.00, 1.00, -18, -12, 1.00)
        case .layeredBlend: (0.90, 0.95, -14, -10, 0.65)
        case .technoLayer: (1.00, 1.00, -20, -13, 1.00)
        case .mosaic: (1.00, 1.00, -22, -15, 1.00)
        default: (0.50, 0.60, -12, -9, 0.50)
        }
        // Incoming owns neutral body by the bass handoff, not at task cleanup.
        let settle = MagicMixAutomationMath.finesseProgress(progress,
            start: max(handoff - 2 * bar, bedReached), end: handoff)
        let midFloor = MagicMixAutomationMath.amplitudeBlendDB(contour.midFloor, -6, amount: spectralBed)
        let highFloor = MagicMixAutomationMath.amplitudeBlendDB(contour.highFloor, -3, amount: spectralBed)
        frame.midEQ = MagicMixAutomationMath.amplitudeBlendDB(
            max(frame.midEQ < 0 ? frame.midEQ * contour.midDepth : frame.midEQ, midFloor), 0, amount: settle)
        frame.highEQ = MagicMixAutomationMath.amplitudeBlendDB(
            max(frame.highEQ < 0 ? frame.highEQ * contour.highDepth : frame.highEQ, highFloor), 0, amount: settle)
        frame.filter = min(max(frame.filter * contour.filterScale, -0.35), 0.44) * Float(1 - settle)
        // The LOW knob is `LowEndChoreography`'s alone (build 330): settling it
        // here would leak the incoming bass in before the downbeat.
        return frame
    }
}
