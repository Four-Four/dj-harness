// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// One placement ranker with explicit evidence profiles. A phrase-only entry
/// cannot supply the same evidence as a paired structural boundary or a sampled
/// techno groove. Profiles preserve those calibrations; they are not separate
/// acceptance rules, and all placements still pass the shared auditions.
enum MixPlacementScorer {
    enum Evidence { case entry, structure, texture }
    struct Features {
        var vocalSafety = 0.0, structuralFit = 0.0, directionFit = 0.0
        var densityFit = 0.0, bassContinuity = 0.0, narrativeFit = 0.0, earlyFit = 0.0
        var salience = 0.0, timbreFit = 0.0, lengthFit = 0.0, textureFit = 0.0, stability = 0.0
        var energyCliff = 0.0, directionShortfall = 0.0
        var cadencePenalty = 0.0, suggestionPenalty = 0.0, gridPenalty = 0.0
        var structuralLift = 0.0, coolAdjustment = 0.0
    }
    private typealias Term = (KeyPath<Features, Double>, Double)
    private static let entry: [Term] = [
        (\.vocalSafety, 0.28), (\.structuralFit, 0.19), (\.directionFit, 0.22),
        (\.densityFit, 0.10), (\.bassContinuity, 0.09), (\.narrativeFit, 0.08), (\.earlyFit, 0.04)]
    private static let heatingEntry: [Term] = [
        (\.vocalSafety, 0.22), (\.structuralFit, 0.16), (\.directionFit, 0.34),
        (\.densityFit, 0.07), (\.bassContinuity, 0.05), (\.narrativeFit, 0.10), (\.earlyFit, 0.03)]
    private static let structure: [Term] = [
        (\.structuralFit, 0.21), (\.vocalSafety, 0.22), (\.directionFit, 0.15),
        (\.salience, 0.08), (\.timbreFit, 0.06), (\.lengthFit, 0.09), (\.narrativeFit, 0.19)]
    private static let texture: [Term] = [
        (\.textureFit, 0.39), (\.stability, 0.16), (\.vocalSafety, 0.25),
        (\.directionFit, 0.10), (\.lengthFit, 0.10)]

    static func score(_ f: Features, evidence: Evidence, intent: MagicMixEnergy) -> Double {
        let terms: [Term] = switch evidence {
        case .entry: intent.isHeating ? heatingEntry : entry
        case .structure: structure
        case .texture: texture
        }
        var result = terms.reduce(0.0) { $0 + f[keyPath: $1.0] * $1.1 }
        switch evidence {
        case .entry:
            if intent.isHeating { result += f.structuralLift }
            result -= f.energyCliff * (intent.isHeating ? 0.85 : 0.55)
            if intent.isHeating { result -= f.directionShortfall * 2.4 }
            if intent == .cool { result += f.energyCliff * 0.55; result += f.coolAdjustment }
        case .structure, .texture:
            result -= f.cadencePenalty
            result -= f.suggestionPenalty * (evidence == .structure ? 0.02 : 0.025)
            result -= f.gridPenalty
            result += f.coolAdjustment
            // Texture already assesses direction over the whole overlap.
            if evidence == .structure { result -= f.directionShortfall * 2.6 }
        }
        return result
    }

    /// Energy evidence has different bandwidths at a single entry, a paired
    /// boundary, and over a whole groove. Keep those scales next to the weights.
    static func directionFit(evidence: Evidence, intent: MagicMixEnergy, heatLift: Double,
                             neutralDifference: Double, coolFit: Double?) -> Double {
        let heat: (Double, Double), cool: (Double, Double), neutralWidth: Double
        switch evidence {
        case .entry: heat = (0.025, 0.14); cool = (0.02, 0.13); neutralWidth = 0.28
        case .structure: heat = (0.02, 0.13); cool = (0.02, 0.13); neutralWidth = 0.22
        case .texture: heat = (0.04, 0.16); cool = (0.05, 0.18); neutralWidth = 0.18
        }
        switch intent {
        case .heat: return HeatSelectionPolicy.regularDirectionFit(lift: heatLift, allowance: heat.0)
        case .doubleHeat: return min(max((heatLift + heat.0) / heat.1, 0), 1)
        case .cool: return coolFit ?? min(max((-heatLift + cool.0) / cool.1, 0), 1)
        case .neutral: return exp(-abs(neutralDifference) / neutralWidth)
        }
    }

    static func descriptorAdjustedScore(placement: Double, audition: Double, repetitionPenalty: Double) -> Double {
        placement * 0.66 + audition * 0.34 - repetitionPenalty
    }

    enum SourceEvidence { case phraseStart, boundary }

    /// Preliminary source-only search is a cost (lower is better), not the
    /// normalized overlap rank above. It cannot authorize a transition itself.
    static func sourceCost(evidence: SourceEvidence, timing: Double, rank: Int, beat: Double,
                           vocal: Double, contrast: Double = 0, cueBonus: Double = 0) -> Double {
        switch evidence {
        case .phraseStart:
            return Double(rank) * beat * 12 + timing + vocal * beat * 36
        case .boundary:
            return timing + Double(rank) * beat * 18 + vocal * beat * 12
                - contrast * beat * 16 - cueBonus * beat * 100
        }
    }

    static func dropAlignmentCost(timing: Double, energyDifference: Double, heatLift: Double,
                                  requiredLift: Double, intent: MagicMixEnergy, vocalOverlap: Double) -> Double {
        let energyCost = intent.isHeating
            ? max(requiredLift - heatLift, 0) * 80
                - HeatSelectionPolicy.rankedLift(max(heatLift, 0), intent: intent) * 12 * intent.heatSelectionStrength
            : abs(energyDifference) * 18
        return timing + energyCost + vocalOverlap * 42
    }
}
