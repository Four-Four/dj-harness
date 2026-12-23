// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Which generator produced a placement. Genre strategy weights candidate
/// types; diagnostics can name them.
enum MixCandidateType: String, Sendable {
    case structural, technoGrid, breakdownSwap, postDropExit
}

/// Genre-selected transition strategy (`.genreStrategy`). A weighting, not a
/// ban: techno families lean toward long layered blends, house families
/// toward the breakdown swap and the post-drop exit with layers capped at 32.
struct MixStrategyProfile: Equatable, Sendable {
    enum Family: Equatable, Sendable { case techno, house }
    let family: Family

    static func family(of genre: String) -> Family? {
        let value = MixPlanner.normalizedGenre(genre)
        guard !value.isEmpty else { return nil }
        if value.contains("house") || value.contains("progressive") || value.contains("melodic") { return .house }
        if value.contains("techno") { return .techno }
        return nil
    }

    /// Both records agree, or one is unlabelled. Conflicting families stay neutral.
    static func profile(outgoingGenre: String, incomingGenre: String) -> MixStrategyProfile? {
        switch (family(of: outgoingGenre), family(of: incomingGenre)) {
        case let (source?, destination?): return source == destination ? MixStrategyProfile(family: source) : nil
        case let (source?, nil): return MixStrategyProfile(family: source)
        case let (nil, destination?): return MixStrategyProfile(family: destination)
        case (nil, nil): return nil
        }
    }

    /// Added to `chooseStyle` suitability.
    func styleBonus(style: MagicMixStyle, bars: Int) -> Double {
        let layered = MixHandoffRules.layeredStyles.contains(style)
        switch family {
        case .techno:
            guard layered else { return 0 }
            return bars >= 64 ? 0.10 : bars >= 32 ? 0.07 : 0
        case .house:
            if layered { return bars > 32 ? -0.10 : 0 }
            return style == .bassSwap || style == .filterDissolve || style == .dropSwitch ? 0.03 : 0
        }
    }

    /// Added to a placement's score before the bounded audition.
    func placementBonus(style: MagicMixStyle, bars: Int, candidateType: MixCandidateType) -> Double {
        let layered = MixHandoffRules.layeredStyles.contains(style)
        switch family {
        case .techno:
            return layered ? (bars >= 64 ? 0.05 : bars >= 32 ? 0.035 : 0) : 0
        case .house:
            var bonus = 0.0
            if candidateType == .breakdownSwap || candidateType == .postDropExit { bonus += 0.05 }
            if layered, bars > 32 { bonus -= 0.06 }
            return bonus
        }
    }
}

extension MixPlanner {
    func strategyProfile(outgoing: MixPlanningDeck, incoming: MixPlanningDeck) -> MixStrategyProfile? {
        guard experimental.contains(.genreStrategy), requestedTransitionStyle == nil else { return nil }
        return MixStrategyProfile.profile(outgoingGenre: outgoing.genre, incomingGenre: incoming.genre)
    }
}
