// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

// Shared value types for planning, execution, preferences and presentation.
enum MagicMixEnergy: String, CaseIterable, Sendable {
    case cool
    case neutral
    case heat
    case doubleHeat

    var isHeating: Bool { self == .heat || self == .doubleHeat }
    /// Stronger musical selection, not extra gain, FX intensity or stretch.
    var heatSelectionStrength: Double {
        self == .doubleHeat ? 1.8 : self == .heat ? HeatSelectionPolicy.regularStrength : 1
    }
}

enum MagicMixIntensity: String, CaseIterable, Sendable {
    case gentle
    case normal
    case wild

    var gestureScale: Double {
        switch self {
        case .gentle: 0.68
        case .normal: 1
        case .wild: 1.24
        }
    }
}

enum MagicMixStyle: String, CaseIterable, Sendable {
    /// The layered choreographies that exchange records without an audible
    /// gesture. Auto may repeat these freely; gestures are rationed.
    static let smoothBlends: Set<MagicMixStyle> = [.invisibleBlend, .layeredBlend, .technoLayer, .mosaic]

    case invisibleBlend
    case mosaic
    case bassSwap
    case filterDissolve
    case echoOut
    case echoCut
    case brake
    case backspin
    case layeredBlend
    case technoLayer
    case dropSwitch
    case loopOut

    var label: String {
        switch self {
        case .invisibleBlend: "INVISIBLE BLEND"
        case .mosaic: "MOSAIC"
        case .bassSwap: "BASS SWAP"
        case .filterDissolve: "FILTER DISSOLVE"
        case .echoOut: "ECHO OUT"
        case .echoCut: "ECHO CUT"
        case .brake: "BRAKE"
        case .backspin: "BACKSPIN"
        case .layeredBlend: "LAYERED BLEND"
        case .technoLayer: "TECHNO LAYER"
        case .dropSwitch: "DROP SWITCH"
        case .loopOut: "LOOP OUT"
        }
    }
}
