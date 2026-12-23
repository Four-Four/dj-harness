// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// The DJ selects a musical family; the planner selects and reports the actual
/// choreography. Nil means Auto. Raw values also migrate the old style menu.
enum MixTransitionFamily: String, CaseIterable, Sendable {
    case blend, bassSwap, filter, echo, dropSwitch, loopOut, brake, backspin

    var label: String {
        switch self {
        case .blend: "Blend"
        case .bassSwap: "Bass Swap"
        case .filter: "Filter"
        case .echo: "Echo"
        case .dropSwitch: "Drop Switch"
        case .loopOut: "Loop Out"
        case .brake: "Brake"
        case .backspin: "Backspin"
        }
    }

    var variants: [MagicMixStyle] {
        switch self {
        case .blend: [.invisibleBlend, .layeredBlend, .technoLayer, .mosaic]
        case .bassSwap: [.bassSwap]
        case .filter: [.filterDissolve]
        case .echo: [.echoOut, .echoCut]
        case .dropSwitch: [.dropSwitch]
        case .loopOut: [.loopOut]
        case .brake: [.brake]
        case .backspin: [.backspin]
        }
    }

    var singleVariant: MagicMixStyle? { variants.count == 1 ? variants.first : nil }
    func contains(_ style: MagicMixStyle) -> Bool { variants.contains(style) }
}
