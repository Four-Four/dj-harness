// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// The five audible transition techniques used by Auto Mix. Styles within a
/// technique may change colour or gesture, but they must share its musical
/// contract. Selection variety is measured here, not by cosmetic style names.
enum TransitionArchetype: String, CaseIterable, Sendable {
    /// A long, almost transparent replacement. No drum removal; it requires
    /// naturally compatible, vocal-light passages.
    case seamless
    /// Harmonic or textural material is layered while incoming drums are held.
    case harmonicLayer
    /// A groove-led techno layer. Incoming drums are held and the isolator,
    /// rather than a second LOW cut, owns the incoming low band.
    case rhythmicLayer
    /// A visible EQ/filter bass trade at a structural boundary.
    case bassExchange
    /// A short source exit or impact: echo, loop, brake, backspin or drop cut.
    case impactExit
}

struct TransitionContract: Equatable, Sendable {
    let archetype: TransitionArchetype
    let proactiveIncomingDrumHold: Bool
    let incomingLowUsesIsolator: Bool
    /// Minimum interval between the outgoing LOW reaching its floor and the
    /// incoming LOW starting its rise. Zero is reserved for explicit impacts.
    let bassSeparationBeats: Double
    let minimumBars: Int

    static func make(for style: MagicMixStyle) -> Self {
        switch style {
        case .invisibleBlend:
            return .init(archetype: .seamless, proactiveIncomingDrumHold: false,
                         incomingLowUsesIsolator: false, bassSeparationBeats: 1, minimumBars: 32)
        case .layeredBlend, .mosaic:
            return .init(archetype: .harmonicLayer, proactiveIncomingDrumHold: true,
                         incomingLowUsesIsolator: false, bassSeparationBeats: 1, minimumBars: 16)
        case .technoLayer:
            return .init(archetype: .rhythmicLayer, proactiveIncomingDrumHold: true,
                         incomingLowUsesIsolator: true, bassSeparationBeats: 1, minimumBars: 32)
        case .bassSwap, .filterDissolve:
            return .init(archetype: .bassExchange, proactiveIncomingDrumHold: false,
                         incomingLowUsesIsolator: false, bassSeparationBeats: 0.5, minimumBars: 16)
        case .echoOut, .echoCut, .loopOut, .brake, .backspin, .dropSwitch:
            return .init(archetype: .impactExit, proactiveIncomingDrumHold: false,
                         incomingLowUsesIsolator: false, bassSeparationBeats: 0, minimumBars: 8)
        }
    }
}

extension MagicMixStyle {
    var transitionContract: TransitionContract { TransitionContract.make(for: self) }
    var transitionArchetype: TransitionArchetype { transitionContract.archetype }
}
