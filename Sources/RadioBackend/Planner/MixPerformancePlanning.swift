// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Build the performed envelope profile and select eligible choreographies from immutable track evidence.
extension MixPlanner {
    /// Converts phrase descriptors into performance decisions. A lower-energy
    /// or less rhythmically dense incoming phrase is introduced louder and
    /// earlier, while the outgoing harmonic layer is held longer. Bass-heavy
    /// pairs retain one clear owner but still receive a multi-bar handoff.
    func transitionPerformanceProfile(
        outgoing: MixPlanningDeck,
        incoming: MixPlanningDeck,
        outgoingStart: TimeInterval,
        incomingEntry: TimeInterval,
        duration: TimeInterval,
        incomingRate: Double,
        handoff: Double,
        bars: Int,
        style: MagicMixStyle,
        incomingBoundaryKind: PhraseKind?
    ) -> TransitionPerformanceProfile {
        let halfBeat = duration / Double(max(bars * 4, 1)) * 0.5
        let outgoingPhrase = phraseProfile(
            outgoing.audioIntelligence,
            at: max(outgoingStart + duration * handoff - halfBeat, outgoingStart)
        )
        let incomingPhrase = phraseProfile(
            incoming.audioIntelligence,
            at: incomingEntry + duration * handoff * incomingRate
        )
        let outgoingFrame = transitionFrame(
            outgoing.audioIntelligence,
            at: max(outgoingStart + duration * handoff - halfBeat, outgoingStart)
        )
        let incomingFrame = transitionFrame(
            incoming.audioIntelligence,
            at: incomingEntry + duration * handoff * incomingRate
        )
        let outgoingDensity = outgoingFrame?.rhythmicDensity ?? outgoingPhrase?.rhythmicDensity
            ?? outgoing.audioIntelligence?.rhythmicDensity ?? 0.5
        let incomingDensity = incomingFrame?.rhythmicDensity ?? incomingPhrase?.rhythmicDensity
            ?? incoming.audioIntelligence?.rhythmicDensity ?? 0.5
        let outgoingBass = outgoingFrame?.bassWeight
            ?? outgoingPhrase?.bassWeight ?? outgoing.audioIntelligence?.bassWeight ?? 0.33
        let incomingBass = incomingFrame?.bassWeight
            ?? incomingPhrase?.bassWeight ?? incoming.audioIntelligence?.bassWeight ?? 0.33
        let outgoingBrightness = outgoingFrame?.brightness ?? outgoingPhrase?.brightness
            ?? outgoing.audioIntelligence?.brightness ?? 0.33
        let incomingBrightness = incomingFrame?.brightness ?? incomingPhrase?.brightness
            ?? incoming.audioIntelligence?.brightness ?? 0.33
        let outgoingLoudness = outgoingFrame?.loudnessDBFS
            ?? outgoingPhrase?.loudnessDBFS ?? outgoing.audioIntelligence?.loudnessDBFS
        let incomingLoudness = incomingFrame?.loudnessDBFS
            ?? incomingPhrase?.loudnessDBFS ?? incoming.audioIntelligence?.loudnessDBFS
        let incomingTargetGain = MagicMixAutomationMath.loudnessMatchedGain(
            outgoingLoudnessDBFS: ProgrammeLevelReference.sourceLevel(programme: outgoing.programmeLoudnessDBFS,
                local: outgoingLoudness, gain: outgoingControls?.gain ?? outgoing.gain, session: outgoing.sessionLoudnessDBFS),
            incomingLoudnessDBFS: incoming.programmeLoudnessDBFS ?? incomingLoudness,
            outgoingGain: outgoingControls?.gain ?? outgoing.gain,
            incomingBaseGain: incomingControls?.gain ?? incoming.gain,
            energyIntent: mixEnergy
        )

        let outgoingIntensity = outgoing.audioIntelligence.map {
            MagicMixAutomationMath.heatIntensity(heatSnapshot($0, at: outgoingStart + duration * handoff - halfBeat))
        } ?? 0.5
        let incomingIntensity = incoming.audioIntelligence.map {
            MagicMixAutomationMath.heatIntensity(heatSnapshot($0, at: incomingEntry + duration * handoff * incomingRate))
        } ?? 0.5
        let energyDeficit = max(outgoingIntensity - incomingIntensity, 0)
        let densityDeficit = max(outgoingDensity - incomingDensity, 0)
        let normalBedLevel = min(max(0.60 + energyDeficit * 0.30 + densityDeficit * 0.16, 0.58), 0.72)
        let techniqueBed: Double = switch style.transitionArchetype {
        case .seamless: min(normalBedLevel, 0.46)
        case .harmonicLayer: normalBedLevel
        case .rhythmicLayer: min(normalBedLevel, 0.54)
        case .bassExchange: min(normalBedLevel, 0.60)
        case .impactExit: min(normalBedLevel, 0.64)
        }
        let bedLevel = mixEnergy.isHeating && style.transitionArchetype != .seamless
            ? max(techniqueBed, 0.64) : techniqueBed
        let normalFullLead = energyDeficit > 0.08 || densityDeficit > 0.10 ? 4.0 : 3.0
        let fullLeadBars: Double = switch style.transitionArchetype {
        case .seamless: max(normalFullLead, 10)
        case .rhythmicLayer: max(normalFullLead, 8)
        case .harmonicLayer: max(normalFullLead, 4)
        case .bassExchange, .impactExit: normalFullLead
        }

        // Keep both channel gains at performance level after the structural
        // handoff. Bass has already changed ownership, so this is a clean
        // percussion/harmony overlap rather than two low ends fighting. Only
        // then start the old deck's long, equal-power release.
        let baseHold: Double = switch style {
        case .invisibleBlend: 7
        case .mosaic: 5
        case .layeredBlend: 4
        case .technoLayer: 8
        case .bassSwap, .filterDissolve: 2
        case .echoOut, .loopOut: 1
        case .dropSwitch, .echoCut, .brake, .backspin: 0
        }
        let heatHold = mixEnergy.isHeating ? 1.5 : 0
        let requestedHold = max(baseHold, heatHold) + energyDeficit * 8 + densityDeficit * 4
        // The exit window keeps a solo reserve after the release. Without
        // subtracting it here a 32-bar swap at 0.75 asked for 2 + 8 bars in
        // the 6 that remained and the hold was squeezed to nothing.
        let remainingBars = max((1 - handoff) * Double(bars)
            - TransitionHandoff.soloReserveBars(style: style, bars: bars), 1)
        // Sustained blends need an actual release, not a long hold followed
        // by a four-bar disappearance. Cut/loop styles retain their gesture.
        let patientBlend = bars >= 32 && (style == .invisibleBlend || style == .technoLayer || style == .layeredBlend)
        let minimumExit = min(patientBlend ? 8 : style == .dropSwitch ? 3 : 4, remainingBars)
        let outgoingHold = min(max(requestedHold, 0), max(remainingBars - minimumExit, 0))
        let baseExit: Double = bars >= 64 ? 10 : bars >= 32 ? 8 : 4
        let heatExitFloor: Double = mixEnergy.isHeating ? min(6, remainingBars) : 0
        let requestedExit = baseExit + energyDeficit * 10 + densityDeficit * 5
        let outgoingExit = min(
            max(requestedExit, minimumExit, heatExitFloor),
            max(remainingBars - outgoingHold, minimumExit)
        )
        let bassSum = outgoingBass + incomingBass
        // The low end (build 330) is chosen as a DJ would choose it, in
        // `lowEndPlan(...)` below: which shape, and how many beats the knobs
        // take. Nothing else in this profile moves the LOW knobs.
        let lowEndExit = MagicMixAutomationMath.transitionExitWindow(handoff: handoff,
            holdBars: outgoingHold, exitBars: outgoingExit, totalBars: bars,
            retainsSourceTail: Self.blendStyles.contains(style))
        let lowEnd = lowEndPlan(style: style, bars: bars, incomingBoundaryKind: incomingBoundaryKind,
                                outgoing: outgoing, handoffTime: outgoingStart + duration * handoff,
                                bassFreeUntil: outgoingStart + duration * lowEndExit.releaseEnd)
        let brightnessSum = outgoingBrightness + incomingBrightness
        let spectralFloor = Float(-min(max(4.5 + brightnessSum * 1.8, 5), 7.5))
        let isDropImpact = incomingBoundaryKind == .drop
            && (style == .bassSwap || style == .dropSwitch)
        let heatBoost: Double = switch mixEnergy {
        case .heat, .doubleHeat: 0.55
        case .neutral: 0
        case .cool: -0.45
        }
        // Dense or already bass-heavy drops need less EQ boost; a quieter
        // incoming section gets more help. These controls describe a brief
        // gesture and always settle back to the user's neutral channel state.
        let dropImpactBoost = isDropImpact
            ? min(max(3.8 - incomingBass * 1.8 - incomingDensity * 0.7 + energyDeficit * 3 + heatBoost, 1.8), 4.2)
            : 0
        let dropPullbackFloor = isDropImpact
            ? min(max(0.62 + energyDeficit * 0.55, 0.62), 0.76)
            : 1
        let tailAttenuation = isDropImpact
            ? min(max(8 + max(bassSum - 0.65, 0) * 7, 8), 12)
            : 12
        let intensityScale = mixIntensity.gestureScale
        let adjustedBed = 0.62 + (bedLevel - 0.62) * intensityScale
        let adjustedPullback = 1 - (1 - dropPullbackFloor) * intensityScale

        let bedBounds: ClosedRange<Double> = style.transitionArchetype == .seamless
            ? 0.34...0.50 : style.transitionArchetype == .rhythmicLayer ? 0.44...0.62 : 0.56...0.78
        return TransitionPerformanceProfile(
            incomingBedLevel: Float(min(max(adjustedBed, bedBounds.lowerBound), bedBounds.upperBound)),
            incomingTargetGain: incomingTargetGain,
            incomingFullLeadBars: fullLeadBars,
            outgoingHoldBars: outgoingHold,
            outgoingExitBars: outgoingExit,
            outgoingSpectralFloor: spectralFloor * Float(intensityScale),
            dropImpactBoostDB: Float(dropImpactBoost * intensityScale),
            dropPullbackFloor: Float(min(max(adjustedPullback, 0.54), 1)),
            outgoingBassTailAttenuationDB: Float(tailAttenuation * intensityScale),
            lowEnd: lowEnd
        )
    }

    /// Auto offers the techno technique only when both metadata and measured
    /// audio describe a compatible, mostly instrumental groove. Alternatives
    /// compete by suitability and the session's recent style history.
    func autoTechnoLayerSuitability(
        outgoing: MixPlanningDeck,
        incoming: MixPlanningDeck,
        candidateID: String,
        bars: Int
    ) -> Double? {
        guard requestedTransitionStyle == nil,
              bars >= 32,
              let outgoingAudio = outgoing.audioIntelligence,
              let incomingAudio = incoming.audioIntelligence,
              outgoingAudio.isCurrent,
              incomingAudio.isCurrent,
              let outgoingBPM = outgoing.effectiveBPM ?? outgoing.bpm,
              let incomingBPM = incoming.bpm,
              outgoingBPM > 0,
              incomingBPM > 0 else { return nil }

        let genreAffinity = min(
            technoGenreAffinity(outgoing.genre),
            technoGenreAffinity(incoming.genre)
        )
        guard genreAffinity >= 0.72 else { return nil }

        let featureFit = MagicMixAutomationMath.technoLayerFit(
            tempoDifference: abs(outgoingBPM / incomingBPM - 1),
            energyDifference: abs(outgoingAudio.energy - incomingAudio.energy),
            densityDifference: abs(outgoingAudio.rhythmicDensity - incomingAudio.rhythmicDensity),
            minimumDensity: min(outgoingAudio.rhythmicDensity, incomingAudio.rhythmicDensity),
            bassDifference: abs(outgoingAudio.bassWeight - incomingAudio.bassWeight),
            maximumVocalPresence: max(outgoingAudio.vocalScore, incomingAudio.vocalScore)
        )
        let timbreFit = TrackIntelligenceAnalyzer.cosineSimilarity(
            outgoingAudio.embedding,
            incomingAudio.embedding
        )
        let phraseAmbiguity = 1 - min(max(min(
            outgoing.phraseConfidence,
            incoming.phraseConfidence
        ), 0), 1)
        let suitability = featureFit * 0.58
            + timbreFit * 0.20
            + genreAffinity * 0.16
            + phraseAmbiguity * 0.06
        guard suitability >= 0.70 else { return nil }

        // Opportunity is evidence, not a coin flip. Audition and recent-style
        // penalties decide whether this suitable alternative wins.
        return suitability
    }

    func technoGenreAffinity(_ genre: String) -> Double {
        let value = Self.normalizedGenre(genre)
        guard !value.isEmpty else { return 0 }
        if value.contains("techno") { return value.contains("melodic") ? 0.82 : 1.0 }
        if value.contains("raw") && value.contains("hypnotic") { return 0.96 }
        if value.contains("peak time") || value.contains("driving") { return 0.92 }
        if value.contains("hard groove") || value.contains("dub tech") { return 0.88 }
        if value.contains("minimal") && value.contains("deep tech") { return 0.76 }
        // Tech House can be manually mixed with the technique, but its vocal
        // and arrangement conventions are too broad to opt in automatically.
        if value.contains("tech house") { return 0.55 }
        return 0
    }

    /// `incomingEntryTime` and `outgoingHandoffTime` let the stem-measured
    /// structure (`stemKind(at:deck:)`) add to the label kinds: an incoming
    /// entering inside its stem-measured intro or breakdown, or an outgoing
    /// handing over inside its stem-measured outro, earns the same bonuses
    /// the labels would.
    func chooseStyle(
        outgoing: MixPlanningDeck,
        incoming: MixPlanningDeck,
        candidateID: String,
        vocalMode: VocalMixMode,
        incomingKind: PhraseKind?,
        outgoingKind: PhraseKind? = nil,
        bars: Int,
        incomingEntryTime: TimeInterval? = nil,
        outgoingHandoffTime: TimeInterval? = nil
    ) -> MagicMixStyle {
        if let requestedTransitionStyle { return requestedTransitionStyle }
        if let single = requestedTransitionFamily?.singleVariant { return single }
        let outgoingAudio = outgoing.audioIntelligence
        let incomingAudio = incoming.audioIntelligence
        let stemIncomingKind = incomingEntryTime.flatMap { stemKind(at: $0, deck: incoming) }
        let stemOutgoingKind = outgoingHandoffTime.flatMap { stemKind(at: $0, deck: outgoing) }
        let incomingEntersIntro = incomingKind == .intro || stemIncomingKind == .intro
        let incomingEntersBreakdown = incomingKind == .breakdown || stemIncomingKind == .breakdown
        let outgoingLeavesOutro = outgoingKind == .outro || stemOutgoingKind == .outro
        let technoSuitability = vocalMode == .instrumental
            ? autoTechnoLayerSuitability(
                outgoing: outgoing,
                incoming: incoming,
                candidateID: candidateID,
                bars: bars
            )
            : nil
        let mosaicSuitability = vocalMode == .instrumental
            ? autoMosaicSuitability(
                outgoing: outgoing,
                incoming: incoming,
                candidateID: candidateID,
                bars: bars
            )
            : nil
        let hasDropPair = outgoing.phraseSections.contains(where: { $0.kind == .drop })
            && incoming.phraseSections.contains(where: { $0.kind == .drop })
        var choices: [MagicMixStyle]
        switch vocalMode {
        case .avoidOverlap:
            choices = hasDropPair
                ? [.dropSwitch, .echoCut, .echoOut, .filterDissolve, .layeredBlend, .loopOut, .bassSwap]
                : [.echoCut, .echoOut, .filterDissolve, .layeredBlend, .loopOut, .bassSwap]
        case .protectOutgoing:
            choices = [.echoCut, .echoOut, .layeredBlend, .filterDissolve, .loopOut, .bassSwap]
        case .revealIncoming:
            choices = hasDropPair
                ? [.dropSwitch, .layeredBlend, .filterDissolve, .loopOut, .bassSwap]
                : [.layeredBlend, .filterDissolve, .loopOut, .bassSwap]
        case .instrumental:
            switch mixEnergy {
            case .heat, .doubleHeat:
                choices = (incomingAudio?.energy ?? 0) > (outgoingAudio?.energy ?? 0)
                    ? [.dropSwitch, .bassSwap, .loopOut, .echoCut, .echoOut, .layeredBlend, .invisibleBlend]
                    : [.loopOut, .echoCut, .echoOut, .dropSwitch, .bassSwap, .layeredBlend, .invisibleBlend]
            case .neutral:
                let bassOverlap = (outgoingAudio?.bassWeight ?? 0.3) + (incomingAudio?.bassWeight ?? 0.3)
                choices = bassOverlap > 0.68
                    ? [.bassSwap, .loopOut, .invisibleBlend, .layeredBlend, .dropSwitch, .filterDissolve, .echoOut]
                    : [.invisibleBlend, .layeredBlend, .dropSwitch, .loopOut, .filterDissolve, .bassSwap, .echoOut]
            case .cool:
                choices = [.filterDissolve, .invisibleBlend, .layeredBlend, .loopOut, .bassSwap, .echoOut]
            }
        }
        if technoSuitability != nil { choices.append(.technoLayer) }
        if mosaicSuitability != nil { choices.append(.mosaic) }
        // The long, nearly invisible blend needs a real overlap to spread its
        // spectral conversation across; the structural search already applies
        // this gate, and the fallback planner must not sneak it in at 16 bars.
        if bars < 32 { choices.removeAll(where: { $0 == .invisibleBlend }) }
        if !hasDropPair { choices.removeAll(where: { $0 == .dropSwitch }) }
        if incomingKind == .drop, hasDropPair, mixEnergy != .cool {
            choices.removeAll(where: { $0 == .dropSwitch })
            choices.insert(.dropSwitch, at: 0)
        }
        if MagicMixAutomationMath.bassSwapIsCoolingDown(recentStyles: recentStyles),
           choices.count > 1 {
            choices.removeAll(where: { $0 == .bassSwap })
        }
        // A guessed beat one must not trigger an emphatic cut/impact. Keep
        // these candidates available for a restrained blend instead. Explicit
        // style selections returned above still belong to the DJ.
        choices.removeAll {
            !MeterMixPolicy.allowsAutoStyle($0, outgoing: outgoing.beatGridMap, incoming: incoming.beatGridMap)
        }
        if let family = requestedTransitionFamily {
            // A family is a constraint, not a hint. Include both echo variants
            // even in passages where Auto would prefer a blend. Long-form
            // siblings still need their own musical suitability evidence.
            choices = family.variants.filter { style in
                switch style {
                case .invisibleBlend: return bars >= 32
                case .technoLayer: return technoSuitability != nil
                case .mosaic: return mosaicSuitability != nil
                default: return true
                }
            }
        }
        choices = choices.filter { permitsStyle($0) }
        // Confidently opposite bass patterns must not be layered for more
        // than two phrases; the swap and effect styles stay available.
        if choices.count > 1 {
            let gated = choices.filter { !bassPatternGateRejects(outgoing: outgoing, incoming: incoming, bars: bars, style: $0) }
            if !gated.isEmpty { choices = gated }
        }
        let strategy = strategyProfile(outgoing: outgoing, incoming: incoming)
        choices.removeAll { $0 == .echoCut && !EchoCutEnvelope.supportsNormalApproach(
            bars: bars, handoff: TransitionHandoff.fallbackFraction(style: .echoCut, bars: bars, energy: mixEnergy)) }
        let recent = Set(recentStyles.suffix(2))
        let recentTechniques = recentStyles.suffix(4).map(\.transitionArchetype)
        let outgoingEnergy = outgoingAudio?.energy ?? 0.5
        let incomingEnergy = incomingAudio?.energy ?? 0.5
        let energyRise = incomingEnergy - outgoingEnergy
        let bassSum = (outgoingAudio?.bassWeight ?? 0.33) + (incomingAudio?.bassWeight ?? 0.33)
        let outgoingDensity = outgoingAudio?.rhythmicDensity ?? 0.5
        let brightnessDifference = abs(
            (outgoingAudio?.brightness ?? 0.33) - (incomingAudio?.brightness ?? 0.33)
        )
        let performanceCycle: [MagicMixStyle] = [
            .invisibleBlend, .mosaic, .layeredBlend, .echoOut, .filterDissolve, .technoLayer, .loopOut,
            .bassSwap, .echoCut, .dropSwitch
        ]
        let cycleSuggestion = performanceCycle[completedMixCount % performanceCycle.count]

        func suitability(_ style: MagicMixStyle) -> Double {
            var score: Double
            switch style {
            case .invisibleBlend:
                score = 0.48 + exp(-abs(energyRise) / 0.18) * 0.22
                if vocalMode == .instrumental { score += 0.23 }
                if bars >= 32 { score += 0.09 }
                if outgoingLeavesOutro || incomingEntersIntro { score += 0.08 }
                score -= max(bassSum - 0.78, 0) * 0.20
            case .mosaic:
                score = 0.44 + (mosaicSuitability ?? 0) * 0.34
                if bars >= 32 { score += 0.08 }
                if vocalMode == .instrumental { score += 0.10 }
                // Mosaic needs distinguishable textures; near-identical
                // records are better served by Invisible or Techno Layer.
                score += min(brightnessDifference, 0.28) * 0.20
                score -= max(bassSum - 0.82, 0) * 0.18
            case .bassSwap:
                score = 0.28 + min(bassSum, 1.2) * 0.18
                if incomingKind == .drop { score += 0.22 }
                else if incomingKind == .chorus { score += 0.08 }
                if outgoingKind == .drop || outgoingKind == .chorus { score += 0.08 }
                if bassSum < 0.58 { score -= 0.16 }
            case .filterDissolve:
                score = 0.34 + brightnessDifference * 0.24
                if mixEnergy == .cool { score += 0.28 }
                if incomingEntersBreakdown || outgoingKind == .breakdown { score += 0.10 }
            case .echoOut:
                score = 0.34
                if vocalMode == .protectOutgoing || vocalMode == .avoidOverlap { score += 0.30 }
                if outgoingLeavesOutro { score += 0.08 }
            case .echoCut:
                score = 0.31
                if vocalMode == .protectOutgoing || vocalMode == .avoidOverlap { score += 0.28 }
                if incomingKind == .drop || incomingKind == .chorus { score += 0.16 }
                if mixEnergy.isHeating { score += 0.10 }
            case .brake, .backspin:
                score = 0.24
                if incomingKind == .drop { score += 0.24 }
                if mixEnergy.isHeating { score += 0.12 }
                if vocalMode != .instrumental { score -= 0.12 }
            case .layeredBlend:
                score = 0.42 + exp(-abs(energyRise) / 0.20) * 0.20
                if vocalMode == .instrumental { score += 0.26 }
                score -= max(bassSum - 0.72, 0) * 0.24
                if outgoingLeavesOutro && incomingKind == .verse { score += 0.12 }
            case .technoLayer:
                score = 0.48 + (technoSuitability ?? 0) * 0.32
                // Ambiguous large-scale structure is exactly where a stable,
                // grid-led techno blend is preferable to inventing a drop.
                let phraseClarity = min(outgoing.phraseConfidence, incoming.phraseConfidence)
                score += max(0.62 - phraseClarity, 0) * 0.18
                if mixEnergy == .neutral { score += 0.05 }
            case .dropSwitch:
                score = 0.30 + max(energyRise, 0) * 0.34
                if incomingKind == .drop { score += 0.32 }
                if mixEnergy.isHeating { score += 0.24 }
                if outgoingKind == .breakdown || outgoingLeavesOutro { score += 0.10 }
            case .loopOut:
                score = 0.38 + outgoingDensity * 0.18
                // Prefer a repeatable instrumental groove, not a chopped
                // sentence. A loop should build intent rather than hide a clash.
                if vocalMode == .instrumental && incomingKind == .drop { score += 0.24 }
                if vocalMode == .avoidOverlap { score -= 0.12 }
                if outgoingKind == .outro || outgoingKind == .breakdown { score -= 0.08 }
            }
            // Variety is a virtue among gestures, not a reason to leave the
            // smooth family. Repeating a blend costs little; repeating an echo,
            // cut or swap costs the full penalty; and the style rotation only
            // nominates a gesture while the room is being heated.
            let smooth = MagicMixStyle.smoothBlends.contains(style)
            if recent.contains(style) { score -= smooth ? 0.10 : 0.34 }
            if previousStyle == style { score -= smooth ? 0.08 : 0.28 }
            let repeatedTechnique = recentTechniques.filter { $0 == style.transitionArchetype }.count
            score -= Double(repeatedTechnique) * 0.09
            if recentTechniques.last == style.transitionArchetype { score -= 0.11 }
            if continuousMixEnabled, cycleSuggestion == style, smooth || mixEnergy.isHeating { score += 0.07 }
            score += (activeStyleAffinities[style.rawValue] ?? 0) * 0.08
            score += strategy?.styleBonus(style: style, bars: bars) ?? 0
            // A conflicting bass layer the gate lets through still costs the
            // layered styles here, so a swap wins when the evidence is close.
            score -= bassPatternPenalty(outgoing: outgoing, incoming: incoming, bars: bars, style: style)
            score += deterministicFraction(candidateID + style.rawValue) * 0.025
            return score
        }

        return choices.max { suitability($0) < suitability($1) }
            ?? requestedTransitionFamily?.variants.first ?? .layeredBlend
    }

    /// Mosaic is an occasional long-form edit, not the new default crossfade.
    /// It needs compatible energy and groove, some useful timbral contrast,
    /// and an instrumental overlap where its layer reveals can be heard.
    func autoMosaicSuitability(
        outgoing: MixPlanningDeck,
        incoming: MixPlanningDeck,
        candidateID: String,
        bars: Int
    ) -> Double? {
        guard requestedTransitionStyle == nil,
              bars >= 32,
              let outgoingAudio = outgoing.audioIntelligence,
              let incomingAudio = incoming.audioIntelligence,
              outgoingAudio.isCurrent,
              incomingAudio.isCurrent else { return nil }
        let timbre = TrackIntelligenceAnalyzer.cosineSimilarity(
            outgoingAudio.embedding,
            incomingAudio.embedding
        )
        let fit = MagicMixAutomationMath.mosaicFit(
            energyDifference: abs(outgoingAudio.energy - incomingAudio.energy),
            densityDifference: abs(
                outgoingAudio.rhythmicDensity - incomingAudio.rhythmicDensity
            ),
            minimumDensity: min(
                outgoingAudio.rhythmicDensity,
                incomingAudio.rhythmicDensity
            ),
            timbreSimilarity: timbre,
            bassDifference: abs(outgoingAudio.bassWeight - incomingAudio.bassWeight)
        )
        guard fit >= 0.67 else { return nil }
        let sourceIdentity = outgoing.url.map(Self.trackIdentity) ?? outgoing.title
        let roll = deterministicFraction(
            "\(sourceIdentity)|\(candidateID)|\(completedMixCount)|mosaic-auto"
        )
        let chance = continuousMixEnabled ? 0.34 : 0.27
        return roll < chance ? fit : nil
    }
}

extension MixPlanner {
    /// The blend styles: their low end is exchanged with a hand on both LOW
    /// knobs, on the phrase downbeat. Everything else is a gesture.
    static let blendStyles: Set<MagicMixStyle> = [.invisibleBlend, .technoLayer, .layeredBlend, .mosaic]

    /// Which low-end shape a transition takes, and how many beats the knobs
    /// move over. This is the research summary made executable:
    ///
    /// - A Bass Swap or Drop Switch into a labelled drop keeps the impact
    ///   exchange (`.dropImpact`).
    /// - When the outgoing's own arrangement removes its bass at the handoff
    ///   (its label is a breakdown, or the stems show the low end absent),
    ///   there is nothing to trade: `.breakdownEntry`.
    /// - A blend under a heating intent, or one whose incoming arrives on a
    ///   drop, takes the `.breath`: bass out, a beat or two of nothing, bass
    ///   in on the one. It is an energy device, so it is not the default.
    /// - Otherwise the `.swap`: one bar for Layered and Invisible Blend, two
    ///   bars for Techno Layer and Mosaic, and a quarter beat for the gesture
    ///   styles. Techno's held drums return midway through its outgoing turn;
    ///   that timing belongs to `TransitionModeRouter` rather than this plan.
    func lowEndPlan(style: MagicMixStyle, bars: Int, incomingBoundaryKind: PhraseKind?,
                    outgoing: MixPlanningDeck, handoffTime: TimeInterval,
                    bassFreeUntil: TimeInterval? = nil) -> LowEndPlan {
        if incomingBoundaryKind == .drop, style == .bassSwap || style == .dropSwitch { return .dropImpact }
        guard Self.blendStyles.contains(style) else { return .gesture }
        if outgoingBassLeaves(at: handoffTime, deck: outgoing, until: bassFreeUntil) {
            return LowEndPlan(shape: .breakdownEntry, swapBeats: 1, breathBeats: 0)
        }
        // Ordinary blends are staged bass handoffs, never simultaneous knob
        // crosses: outgoing bass leaves, a short phrase-aware space follows,
        // then incoming bass arrives on the one. The deeper rhythmic styles
        // take longer; explicit impact/gesture styles retain their own move.
        let outgoingMoveBeats: Double = switch style {
        case .technoLayer: 8
        case .mosaic: 8
        default: 4
        }
        let separation = max(style.transitionContract.bassSeparationBeats,
                             mixEnergy.isHeating || incomingBoundaryKind == .drop ? 2 : 1)
        return LowEndPlan(shape: .breath, swapBeats: outgoingMoveBeats, breathBeats: separation)
    }
}
