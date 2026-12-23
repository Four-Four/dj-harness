// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Shared, immutable transition score for descriptor screening, PCM audition
/// and performance. The live conductor consumes its prepared keyframes;
/// placement and shortlist screening use immutable background-planner inputs.
enum TransitionEnvelope {
    struct DeckControls: Equatable, Sendable {
        let gain: Float
        let low: Float
        let mid: Float
        let high: Float
        let filter: Float
        let lowIsolator: Float
        var tempoPercent: Double
        let effectsEnabled: Bool
        let masterTempoEnabled: Bool
        let echo: Float
        let echoBeats: Double
        let delay: Float
        let delayBeats: Double
        let reverb: Float
        let flanger: Float
        let flangerBeats: Double
        let distortion: Float
        let vocalsEnabled: Bool
        let instrumentsEnabled: Bool
        let drumsEnabled: Bool
        var bassEnabled: Bool = true
    }

    enum VocalMixMode: String, Sendable {
        case instrumental = "INSTRUMENTAL LAYER"
        case protectOutgoing = "PROTECT OUTGOING VOCAL"
        case revealIncoming = "REVEAL INCOMING VOCAL"
        case avoidOverlap = "VOCAL SAFE SWITCH"
    }

    struct TransitionPlan: Sendable {
        let bars: Int
        let style: MagicMixStyle
        let startTime: TimeInterval
        let incomingEntryTime: TimeInterval
        let bassHandoff: Double
        var handoff: TransitionHandoff { TransitionHandoff(plan: self) }
        let vocalMode: VocalMixMode
        let tempoTargetPercent: Double
        let heatLift: Double
        let performance: TransitionPerformanceProfile
        let outgoingBoundaryKind: PhraseKind?
        let incomingBoundaryKind: PhraseKind?
        var isEmergency = false
        var isSelectedEchoExit = false
        var vocalArrangement: VocalMixArrangement? = nil
        var stemVocalHandover: StemVocalHandover? = nil
        var musicalSafety: MixMusicalSafety.Mode = .standard
        var percussionBridge = false
        var accent: TransitionAccent? = nil
        var musicalPlacement: MusicalPlacementKnowledge.Assessment? = nil
        /// A non-overlapping handoff: fade the outgoing channel to silence,
        /// then fade the incoming channel up. Used when rhythmic overlap cannot
        /// be proved safe, and by the mini player's explicit Next action.
        var isSequentialFade = false
        /// Bounded clean-audio correction applied to the source position at
        /// launch. Positive values advance the incoming source in beat units.
        var launchPhaseAdvanceBeats = 0.0
        /// Descriptor/arrangement quality, including edge preference but not
        /// the relative waiting cost. Carried into the final PCM comparison.
        var placementScore: Double? = nil
    }

    struct TransitionPerformanceProfile: Sendable {
        let incomingBedLevel: Float
        let incomingTargetGain: Float
        let incomingFullLeadBars: Double
        let outgoingHoldBars: Double
        let outgoingExitBars: Double
        let outgoingSpectralFloor: Float
        let dropImpactBoostDB: Float
        let dropPullbackFloor: Float
        let outgoingBassTailAttenuationDB: Float
        /// How the two channel LOW knobs move (build 330). See `LowEndPlan`
        /// and `LowEndChoreography`; this replaces the constant-power bass
        /// crossfade and the build-327 phrase trade.
        var lowEnd: LowEndPlan = .swap(beats: 2)

        /// The low-end exchange width in bars, for readers that think in
        /// bars: the stem-assist drum release and the repair tuner.
        var bassExchangeBars: Double { lowEnd.swapBars }
    }

    static func frame(progress p: Double, plan: TransitionPlan, source: DeckControls,
                      intensity: MagicMixIntensity) -> TransitionAutomationKeyframe {
        let proposed = composedFrame(progress: p, plan: plan, source: source, intensity: intensity)
        // Compose all style, voice and accent moves first, then bound the
        // result to the same EQ law used by the actual channel. Leave invalid
        // numbers invalid: the safety validator must still reject corruption.
        func boundedEQ(_ frame: DeckAutomationFrame) -> DeckAutomationFrame {
            var result = frame
            if result.lowEQ.isFinite { result.lowEQ = ChannelEQLaw.clamp(result.lowEQ) }
            if result.midEQ.isFinite { result.midEQ = ChannelEQLaw.clamp(result.midEQ) }
            if result.highEQ.isFinite { result.highEQ = ChannelEQLaw.clamp(result.highEQ) }
            return result
        }
        return .init(progress: proposed.progress, outgoing: boundedEQ(proposed.outgoing),
            incoming: boundedEQ(proposed.incoming), permitsOutgoingCut: proposed.permitsOutgoingCut)
    }

    private static func composedFrame(progress p: Double, plan: TransitionPlan, source: DeckControls,
                                      intensity: MagicMixIntensity) -> TransitionAutomationKeyframe {
        if plan.isSequentialFade {
            return sequentialFrame(progress: p, plan: plan, source: source)
        }
        if plan.style == .backspin && !plan.isEmergency {
            return Backspin.frame(progress: p, plan: plan, source: source)
        }
        if plan.style == .echoCut && !plan.isEmergency {
            return EchoCutEnvelope.frame(progress: p, plan: plan, source: source)
        }
        if plan.isEmergency {
            return EmergencyMixPolicy.frame(progress: p, source: source, incomingGain: plan.performance.incomingTargetGain,
                                            bars: plan.bars, lowEnd: plan.performance.lowEnd)
        }
        let style = plan.style
        let isBlend = [MagicMixStyle.invisibleBlend, .layeredBlend, .technoLayer, .mosaic].contains(style)
        let longLayer = LongLayerChoreography.applies(to: plan)
        let targetGain = plan.performance.incomingTargetGain
        var outMid = source.mid
        var outHigh = source.high
        var inMid: Float = -12
        var inHigh: Float = -9
        var outFilter = source.filter
        var inFilter: Float = 0
        var outEcho: Float = 0
        var outReverb: Float = 0
        var outFlanger: Float = 0
        var outDelay: Float = 0

        // Only non-layered styles use these initial upper-band contours.
        // Layered contours, outgoing EQ and every effect gesture have one
        // authoritative bar-relative pass below; don't calculate dead copies.
        switch style {
        case .invisibleBlend, .mosaic, .technoLayer:
            break
        case .bassSwap:
            inMid = lerp(-12, 0, smooth(segment(p, 0.05, 0.42)))
            inHigh = lerp(-9, 0, smooth(segment(p, 0.02, 0.35)))
        case .filterDissolve:
            inMid = lerp(-9, 0, smooth(segment(p, 0.10, 0.56)))
            inHigh = lerp(-6, 0, smooth(segment(p, 0.05, 0.42)))
        case .echoOut:
            inHigh = lerp(-9, 0, smooth(segment(p, 0.02, 0.30)))
            inMid = lerp(-12, 0, smooth(segment(p, 0.10, 0.45)))
        case .echoCut:
            break // Dedicated source-cut/tail envelope above.
        case .brake, .backspin:
            inHigh = lerp(-9, 0, smooth(segment(p, 0.12, 0.48)))
            inMid = lerp(-18, 0, smooth(segment(p, 0.22, 0.62)))
            outFilter = lerp(source.filter, 0.48, smooth(segment(p, plan.bassHandoff - 0.04, plan.bassHandoff)))
        case .layeredBlend:
            if !longLayer {
                inHigh = lerp(-9, 0, smooth(segment(p, 0, 0.28)))
                inMid = lerp(-12, 0, smooth(segment(p, 0.14, 0.52)))
            }
        case .dropSwitch:
            inHigh = lerp(-9, 0, smooth(segment(p, 0.12, 0.44)))
            inMid = lerp(-5, 0, smooth(segment(p, 0.72, 0.78)))
        case .loopOut:
            inHigh = lerp(-12, 0, smooth(segment(p, 0.20, 0.58)))
            inMid = lerp(-18, 0, smooth(segment(p, 0.30, 0.76)))
        }

        // Low end (build 330): the channel LOW knobs follow `LowEndChoreography`
        // once the exit window is known below. The drop-impact styles keep
        // their tight 0.75-bar impact exchange, which also shapes gain and the
        // upper bands, so that frame is computed here.
        let bar = 1 / Double(max(plan.bars, 1))
        let handoff = plan.bassHandoff
        let lowEnd = plan.performance.lowEnd
        let dropImpact: MagicMixDropImpactFrame? = lowEnd.shape == .dropImpact
            ? MagicMixAutomationMath.dropImpactFrame(
                progress: p,
                handoff: handoff,
                barFraction: bar,
                outgoingStart: min(source.low, 0),
                incomingBoostDB: plan.performance.dropImpactBoostDB,
                pullbackFloor: plan.performance.dropPullbackFloor,
                outgoingTailAttenuationDB: plan.performance.outgoingBassTailAttenuationDB
            )
            : nil

        // Establish the incoming percussion/harmonic bed before the main gain
        // exchange. The crossfade leads into the phrase boundary and uses one
        // shared curve; neither deck can fade independently anymore, and the
        // incoming track owns the room when its new section arrives.
        let window = blendWindow(for: plan)
        let layerBars = window.layerBars
        let layerStart = max(handoff - layerBars * bar, 0)
        // Long layers use their runway for the gain rise, instead of holding
        // a flat bed then exchanging faders in the final three or four bars.
        let patientBlend = plan.bars >= 32 && handoff >= 0.5
            && (style == .invisibleBlend || style == .technoLayer || style == .layeredBlend)
        let gainLeadBars = patientBlend ? max(plan.performance.incomingFullLeadBars, longLayer ? 16 : 8)
            : plan.performance.incomingFullLeadBars
        let fullLevelStart = max(
            handoff - gainLeadBars * bar,
            layerStart
        )
        let bedRiseBars: Double = plan.bars >= 64 ? 4 : (plan.bars >= 32 ? 3 : 2)
        let bedReached = min(layerStart + bedRiseBars * bar, fullLevelStart)
        let exitWindow = MagicMixAutomationMath.transitionExitWindow(
            handoff: handoff,
            holdBars: plan.performance.outgoingHoldBars,
            exitBars: plan.performance.outgoingExitBars,
            totalBars: plan.bars,
            retainsSourceTail: isBlend || style == .loopOut || style == .echoOut
        )
        let exitEnd = exitWindow.releaseEnd
        // Rolls and echoes are audible exits, not preparation for an already
        // silent channel. Hold bounded support, then spend the requested
        // release bars at the END of the transition.
        let effectExitBars = style == .echoOut
            ? min(max(plan.performance.outgoingExitBars, 1), 6)
            : max(plan.performance.outgoingExitBars, 1)
        let sourceReleaseStart = style == .loopOut || style == .echoOut
            ? max(handoff, exitEnd - effectExitBars * bar)
            : patientBlend
                ? min(exitWindow.releaseStart, max(handoff, exitEnd - 8 * bar))
                : exitWindow.releaseStart
        let gainFrame = MagicMixAutomationMath.transitionGainFrame(
            progress: p,
            layerStart: layerStart,
            bedReached: bedReached,
            fullLevelStart: fullLevelStart,
            handoff: handoff,
            sourceReleaseStart: sourceReleaseStart,
            exitEnd: exitEnd,
            bedLevel: plan.performance.incomingBedLevel
        )
        // The two LOW knobs. Every shape but the drop impact is a hand on the
        // desk: the incoming waits at the whisper, the exchange lands on the
        // downbeat, the outgoing rests at 8 o'clock until its fader leaves.
        let lowFrame = LowEndChoreography.frame(lowEnd, context: .init(
            progress: p, handoff: handoff, barFraction: bar, outgoingSourceLowDB: source.low,
            exitReleaseStart: sourceReleaseStart, exitEnd: exitEnd))
        let outLow: Float = dropImpact.map { ChannelEQLaw.clamp($0.outgoingLow) } ?? lowFrame.outgoingLowDB
        var inLow: Float = dropImpact.map { ChannelEQLaw.clamp($0.incomingLow) } ?? lowFrame.incomingLowDB
        var incomingLowIsolator: Float = 0
        if dropImpact == nil, style.transitionContract.incomingLowUsesIsolator {
            // Rhythmic Layer has one visible low-end authority: the incoming
            // isolator. Do not stack a LOW cut on top of it. It reaches unity
            // at the same phrase point as every other accepted frame.
            incomingLowIsolator = LowIsolatorMath.controlValue(forGainDB: inLow)
            inLow = 0
        }
        var inGain = targetGain * gainFrame.incoming
        var outGain = source.gain * gainFrame.outgoing
        if style == .dropSwitch {
            // Cut the SOURCE on beat one (TransitionHandoff), not its
            // post-effects fader. Keep the short echo return audible, then
            // close it in the last beat of its one-bar decay.
            let cut = Float(smooth(segment(p, handoff - bar / 64, handoff)))
            outGain *= Float(1 - smooth(segment(p, handoff + bar * 0.75, handoff + bar)))
            inGain = max(inGain, targetGain * cut)
        }
        let spectralTakeover = smooth(segment(p, fullLevelStart, handoff))
        // Style coloration must not quietly remove the source spectrum before
        // the incoming deck is established. Make the shared content-aware
        // carve authoritative, then let the vocal choreography override mids.
        // Bass has its own ownership exchange. Do not also strip the roll's
        // percussion/body with a deep whole-spectrum carve plus a high HPF.
        // Existing user cuts and the later vocal protection still take priority.
        let spectralFloor = style == .loopOut
            ? max(plan.performance.outgoingSpectralFloor, -2.5)
            : style == .echoOut ? max(plan.performance.outgoingSpectralFloor, -3.5)
            : plan.performance.outgoingSpectralFloor
        let outgoingHighTarget = min(source.high, spectralFloor)
        let outgoingMidTarget = min(source.mid, spectralFloor)
        if longLayer {
            let bands = LongLayerChoreography.bands(progress: p, plan: plan, source: source,
                                                   layerStart: layerStart, exitEnd: exitEnd)
            inHigh = bands.incomingHigh
            inMid = bands.incomingMid
            outHigh = bands.outgoingHigh
            outMid = bands.outgoingMid
        } else if style == .invisibleBlend {
            // Spread the spectral conversation across the overlap. The new
            // texture becomes audible well before its bass, while the old
            // record is only carved after that texture is established.
            let textureStart = max(layerStart, handoff - bar * 28)
            let textureKnee = max(textureStart + bar * 6, handoff - bar * 12)
            let bodyStart = max(textureStart + bar * 6, handoff - bar * 20)
            let bodyKnee = max(bodyStart + bar * 4, handoff - bar * 8)
            inHigh = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: textureStart,
                knee: textureKnee,
                end: handoff,
                startDB: -12,
                kneeDB: -5.5,
                endDB: -1
            )
            inMid = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: bodyStart,
                knee: bodyKnee,
                end: handoff,
                startDB: -18,
                kneeDB: -9,
                endDB: -2
            )
            let sourceCarveStart = max(handoff - bar * 8, fullLevelStart)
            let sourceCarveKnee = min(handoff + bar * 3, max(exitEnd, handoff + bar * 3))
            let sourceCarveEnd = max(exitEnd, sourceCarveKnee + bar * 2)
            outHigh = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: sourceCarveStart,
                knee: sourceCarveKnee,
                end: sourceCarveEnd,
                startDB: source.high,
                kneeDB: min(source.high, -2.5),
                endDB: outgoingHighTarget
            )
            outMid = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: max(sourceCarveStart + bar * 2, fullLevelStart),
                knee: sourceCarveKnee,
                end: sourceCarveEnd,
                startDB: source.mid,
                kneeDB: min(source.mid, -3.5),
                endDB: outgoingMidTarget
            )
            let settle = MagicMixAutomationMath.finesseProgress(
                p,
                start: handoff,
                end: min(handoff + bar * 5, 0.99)
            )
            inHigh = MagicMixAutomationMath.amplitudeBlendDB(inHigh, 0, amount: settle)
            inMid = MagicMixAutomationMath.amplitudeBlendDB(inMid, 0, amount: settle)
        } else if style == .mosaic {
            let detailStart = max(layerStart, handoff - bar * 26)
            let detailKnee = max(detailStart + bar * 5, handoff - bar * 13)
            let bodyStart = max(detailStart + bar * 5, handoff - bar * 20)
            let bodyKnee = max(bodyStart + bar * 4, handoff - bar * 7)
            inHigh = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: detailStart,
                knee: detailKnee,
                end: handoff,
                startDB: -15,
                kneeDB: -5,
                endDB: -1.5
            )
            inMid = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: bodyStart,
                knee: bodyKnee,
                end: handoff + bar * 3,
                startDB: -20,
                kneeDB: -8,
                endDB: 0
            )
            let filterOpen = MagicMixAutomationMath.finesseProgress(
                p,
                start: detailStart,
                end: handoff - bar * 2
            )
            inFilter = lerp(0.24, 0, filterOpen)

            // The old record keeps recognizable body between incoming tiles,
            // then gives up upper-band ownership only once both incoming tiles
            // are established.
            let sourceCarveStart = max(handoff - bar * 7, fullLevelStart)
            let sourceCarveEnd = max(exitEnd, handoff + bar * 6)
            outHigh = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: sourceCarveStart,
                knee: handoff + bar * 2,
                end: sourceCarveEnd,
                startDB: source.high,
                kneeDB: min(source.high, -3),
                endDB: outgoingHighTarget
            )
            outMid = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: sourceCarveStart + bar * 2,
                knee: handoff + bar * 3,
                end: sourceCarveEnd,
                startDB: source.mid,
                kneeDB: min(source.mid, -4),
                endDB: outgoingMidTarget
            )
        } else if style == .technoLayer {
            // Techno Layer previously combined several independent curves with
            // max(), which let the winning EQ policy change abruptly in the
            // middle of a blend. Use one amplitude-domain path for each band.
            // High texture arrives first; body follows; neither reaches neutral
            // until after the new low end has taken ownership at the handoff.
            let textureStart = max(layerStart, handoff - bar * 24)
            let textureKnee = max(textureStart + bar * 4, handoff - bar * 8)
            let bodyStart = max(textureStart + bar * 4, handoff - bar * 18)
            let bodyKnee = max(bodyStart + bar * 4, handoff - bar * 6)
            inHigh = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: textureStart,
                knee: textureKnee,
                end: handoff,
                startDB: -12,
                kneeDB: -5.5,
                endDB: -1.5
            )
            inMid = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: bodyStart,
                knee: bodyKnee,
                end: handoff,
                startDB: -18,
                kneeDB: -9,
                endDB: -2.5
            )
            let filterKnee = MagicMixAutomationMath.finesseProgress(
                p,
                start: textureStart,
                end: textureKnee
            )
            let filterRelease = MagicMixAutomationMath.finesseProgress(
                p,
                start: textureKnee,
                end: handoff
            )
            inFilter = p <= textureKnee
                ? lerp(0.38, 0.14, filterKnee)
                : lerp(0.14, 0, filterRelease)

            let sourceCarveStart = max(handoff - bar * 8, fullLevelStart)
            let sourceCarveKnee = handoff
            let sourceCarveEnd = min(
                max(sourceReleaseStart + bar * 4, handoff + bar * 6),
                max(exitEnd, handoff + bar * 6)
            )
            outHigh = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: sourceCarveStart,
                knee: sourceCarveKnee,
                end: sourceCarveEnd,
                startDB: source.high,
                kneeDB: min(source.high, -2.5),
                endDB: outgoingHighTarget
            )
            outMid = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: max(sourceCarveStart + bar * 2, fullLevelStart),
                knee: sourceCarveKnee,
                end: sourceCarveEnd,
                startDB: source.mid,
                kneeDB: min(source.mid, -3.5),
                endDB: outgoingMidTarget
            )

            // Return the new channel to genuinely neutral controls while the
            // old channel is still leaving. settleIncoming() then has no hidden
            // 1.5/2.5 dB jump at the end of the automation task.
            let leadSettleEnd = min(handoff + bar * 4, 0.985)
            let leadSettle = MagicMixAutomationMath.finesseProgress(
                p,
                start: handoff,
                end: leadSettleEnd
            )
            inHigh = MagicMixAutomationMath.amplitudeBlendDB(inHigh, 0, amount: leadSettle)
            inMid = MagicMixAutomationMath.amplitudeBlendDB(inMid, 0, amount: leadSettle)
        } else if style == .layeredBlend {
            // The old record is a layer after the handoff, not a ghost. The
            // build-285 log measured the outgoing at -16 dB for eight bars of
            // hold: its carve reached the spectral floor at the handoff, on
            // top of the bass exchange and the bounded-power fader support.
            // Stage the carve like the other layered styles: a shallow knee at
            // the handoff and the floor only as the release begins.
            let sourceCarveStart = max(handoff - bar * 6, fullLevelStart)
            let sourceCarveKnee = handoff
            let sourceCarveEnd = min(
                max(sourceReleaseStart + bar * 2, handoff + bar * 4),
                max(exitEnd, handoff + bar * 4)
            )
            outHigh = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: sourceCarveStart,
                knee: sourceCarveKnee,
                end: sourceCarveEnd,
                startDB: source.high,
                kneeDB: min(source.high, -2.5),
                endDB: outgoingHighTarget
            )
            outMid = MagicMixAutomationMath.finessedBandValue(
                progress: p,
                start: max(sourceCarveStart + bar * 2, fullLevelStart),
                knee: sourceCarveKnee,
                end: sourceCarveEnd,
                startDB: source.mid,
                kneeDB: min(source.mid, -3.5),
                endDB: outgoingMidTarget
            )
            inHigh = max(inHigh, lerp(-9, 0, spectralTakeover))
            inMid = max(inMid, lerp(-12, 0, spectralTakeover))
        } else {
            outHigh = lerp(
                source.high,
                outgoingHighTarget,
                spectralTakeover
            )
            outMid = source.mid
            inHigh = max(inHigh, lerp(-9, 0, spectralTakeover))
            inMid = max(inMid, lerp(-12, 0, spectralTakeover))
        }

        // Fine arrangements use the timed, bounded voice carve below. Do not
        // stack the old whole-overlap mid-band exchange on top of it.
        switch plan.vocalArrangement == nil ? plan.vocalMode : .instrumental {
        case .avoidOverlap:
            let patientLayer = style == .technoLayer || style == .invisibleBlend || style == .mosaic
            let exchangeLead = patientLayer ? bar * 2 : bar * 0.5
            let exchangeTail = patientLayer ? bar * 2 : bar * 0.5
            let vocals = MagicMixAutomationMath.bandExchange(
                progress: p,
                start: handoff - exchangeLead,
                end: handoff + exchangeTail,
                outgoingStart: source.mid
            )
            outMid = vocals.outgoingLow
            inMid = vocals.incomingLow
            let highCarveEnd = handoff + (patientLayer ? bar * 4 : bar)
            outHigh = min(
                outHigh,
                MagicMixAutomationMath.amplitudeBlendDB(
                    source.high,
                    -8,
                    amount: MagicMixAutomationMath.finesseProgress(
                        p,
                        start: handoff,
                        end: highCarveEnd
                    )
                )
            )
        case .protectOutgoing:
            let patientLayer = style == .technoLayer || style == .invisibleBlend || style == .mosaic
            let exchangeStart = handoff - (patientLayer ? bar : 0)
            let exchangeEnd = handoff + (patientLayer ? bar * 4 : bar * 2)
            let vocals = MagicMixAutomationMath.bandExchange(
                progress: p,
                start: exchangeStart,
                end: exchangeEnd,
                outgoingStart: source.mid
            )
            outMid = vocals.outgoingLow
            inMid = vocals.incomingLow
        case .revealIncoming:
            let patientLayer = style == .technoLayer || style == .invisibleBlend || style == .mosaic
            let exchangeLead = patientLayer ? bar * 4 : bar * 2
            let exchangeTail = patientLayer ? bar : 0
            let vocals = MagicMixAutomationMath.bandExchange(
                progress: p,
                start: handoff - exchangeLead,
                end: handoff + exchangeTail,
                outgoingStart: source.mid
            )
            outMid = vocals.outgoingLow
            inMid = vocals.incomingLow
        case .instrumental:
            if style != .technoLayer && style != .invisibleBlend && style != .mosaic && style != .layeredBlend {
                outMid = lerp(source.mid, outgoingMidTarget, spectralTakeover)
            }
        }

        // The prepared vocal timeline below handles detected line boundaries.
        // Stems handle vocal-only removal when ready; broad EQ stays modest
        // and the incoming channel is released by the musical handoff.

        if let dropImpact {
            // Make the pre-drop retreat unmistakably intentional while the old
            // bass still carries the room. At beat one, the incoming channel
            // can push slightly beyond its steady level and EQ neutral, then
            // every control returns smoothly to its normal setting.
            inGain = min(inGain * dropImpact.incomingGainScale, 1.08)
            outMid = min(outMid, source.mid + dropImpact.outgoingMidTrimDB)
            outHigh = min(outHigh, source.high + dropImpact.outgoingHighTrimDB)
            switch plan.vocalMode {
            case .instrumental, .revealIncoming:
                if dropImpact.incomingMidBoostDB > 0.000_1 {
                    inMid = max(inMid, dropImpact.incomingMidBoostDB)
                }
            case .avoidOverlap, .protectOutgoing:
                break
            }
            if dropImpact.incomingHighBoostDB > 0.000_1 {
                inHigh = max(inHigh, dropImpact.incomingHighBoostDB)
            }
        }

        if isBlend {
            // Introduce the new texture high-passed, opening before its bass
            // takes ownership. The outgoing HPF rises later, thinning the old
            // layer without withdrawing both basslines at the same instant.
            // These contours pass through the same audibility budget below
            // in descriptor, PCM and live playback; no extra live-only sweep.
            // LOW at 7 o'clock is a shelf, not a kill. Keep the incoming HPF
            // engaged until the same handoff that opens its low end. Opening
            // it two bars early leaked kick body and upper bass above the LOW
            // shelf, making otherwise aligned records sound rhythmically busy.
            let incomingOpen = MagicMixAutomationMath.finesseProgress(p,
                start: max(handoff - 2 * bar, layerStart),
                end: max(handoff, layerStart + bar))
            inFilter = max(inFilter, Float(0.68 * (1 - incomingOpen)))
            let outgoingThin = MagicMixAutomationMath.finesseProgress(p,
                start: max(handoff - 3 * bar, fullLevelStart), end: exitEnd)
            // Respect an existing manual low-pass instead of crossing through
            // neutral into the opposite filter during an automatic blend.
            if source.filter >= 0 {
                outFilter = max(outFilter, lerp(source.filter, max(source.filter, 0.48), outgoingThin))
            }
        }

        // Effects are gestures measured in bars, not percentages of the
        // entire mix. The former implementation could smear an echo across
        // ten-plus bars in a long transition.
        outEcho = 0
        outReverb = 0
        outFlanger = 0
        outDelay = 0
        let oneBarGesture = smooth(segment(p, handoff - bar, handoff))
            * (1 - smooth(segment(p, handoff, handoff + bar)))
        switch style {
        case .invisibleBlend:
            break
        case .mosaic:
            // Two restrained texture gestures articulate the tiles without
            // announcing an effect transition or washing out the transients.
            let earlyTile = smooth(segment(p, handoff - bar * 12, handoff - bar * 9))
                * (1 - smooth(segment(p, handoff - bar * 7, handoff - bar * 5)))
            let lateTile = smooth(segment(p, handoff - bar * 4, handoff - bar * 2))
                * (1 - smooth(segment(p, handoff + bar, handoff + bar * 3)))
            outDelay = Float(0.07 * earlyTile)
            outReverb = Float(0.06 * lateTile)
        case .echoOut:
            // Echo is the exit, not a one-bar accent at the bass exchange.
            // Charge it while the source is audible, retain it through the
            // fader release, and close it with the final beat. Channel gain
            // sits AFTER the effects, so an early fader zero also kills tails.
            // Keep this bar-relative even for a 64-bar blend: do not echo for
            // its whole post-handoff quarter while waiting for the exit.
            let echoRise = smooth(segment(p, sourceReleaseStart - bar * 2, sourceReleaseStart))
            let echoRelease = smooth(segment(p, max(sourceReleaseStart, exitEnd - bar), exitEnd))
            outEcho = Float(0.52 * echoRise * (1 - echoRelease))
            outFilter = lerp(source.filter, 0.58, smooth(segment(p, handoff - bar, handoff + bar)))
        case .echoCut:
            break // Dedicated source-cut/tail envelope above.
        case .brake, .backspin:
            break
        case .dropSwitch:
            outEcho = Float(0.36 * oneBarGesture)
            let flangerGesture = smooth(segment(p, handoff - bar * 2, handoff - bar))
                * (1 - smooth(segment(p, handoff - bar, handoff)))
            outFlanger = Float(0.20 * flangerGesture)
        case .filterDissolve:
            inFilter = lerp(0.82, 0, smooth(segment(p, handoff - bar * 4, handoff)))
            outFilter = lerp(source.filter, -0.78, smooth(segment(p, handoff - bar * 2, handoff + bar * 2)))
            outReverb = Float(0.18 * oneBarGesture)
        case .bassSwap:
            outFilter = lerp(source.filter, 0.68, smooth(segment(p, handoff, handoff + bar * 2)))
            outDelay = Float(0.16 * oneBarGesture)
        case .layeredBlend:
            let twoBarGesture = smooth(segment(p, handoff - bar * 2, handoff))
                * (1 - smooth(segment(p, handoff, handoff + bar * 2)))
            outReverb = Float(0.14 * twoBarGesture)
        case .technoLayer:
            // Texture motion is deliberately subtle and phrase-length. Delay
            // adds depth around the bass exchange without announcing an FX-out.
            let fourBarGesture = smooth(segment(p, handoff - bar * 4, handoff - bar * 2))
                * (1 - smooth(segment(p, handoff + bar, handoff + bar * 4)))
            outDelay = Float(0.10 * fourBarGesture)
            outReverb = Float(0.07 * fourBarGesture)
        case .loopOut:
            outEcho = Float(0.48 * oneBarGesture)
            outDelay = Float(0.14 * oneBarGesture)
            if source.filter >= 0 {
                outFilter = lerp(source.filter, max(source.filter, 0.48),
                    smooth(segment(p, handoff - bar * 2, handoff + bar)))
            }
        }
        let gestureScale = Float(intensity.gestureScale)
        outEcho = min(outEcho * gestureScale, 0.78)
        outDelay = min(outDelay * gestureScale, 0.60)
        outReverb = min(outReverb * gestureScale, 0.55)
        outFlanger = min(outFlanger * gestureScale, 0.48)

        // The render timeline itself must finish in exactly the same state as
        // the post-mix channel. Cleanup is a confirmation, not an extra gain or
        // EQ move. The incoming is settled by the handoff; the outgoing can
        // retain a quiet, filtered tail until the final beat. The LOW knobs
        // are the choreography's alone: nothing here trims them further.
        let terminalSettle = MagicMixAutomationMath.terminalSettlementProgress(
            progress: p,
            handoff: handoff,
            barFraction: bar
        )
        inGain = lerp(inGain, targetGain, terminalSettle)
        inMid = MagicMixAutomationMath.amplitudeBlendDB(inMid, 0, amount: terminalSettle)
        inHigh = MagicMixAutomationMath.amplitudeBlendDB(inHigh, 0, amount: terminalSettle)
        inFilter = lerp(inFilter, 0, terminalSettle)

        // The outgoing isolator remains a manual control. Most techniques use
        // channel LOW for the incoming; Rhythmic Layer deliberately uses the
        // incoming isolator so its groove handoff is visibly and audibly
        // distinct, without stacking two low-band cuts.
        var outgoingFrame = DeckAutomationFrame(
            gain: outGain,
            lowEQ: outLow,
            midEQ: outMid,
            highEQ: outHigh,
            filter: outFilter,
            lowIsolator: source.lowIsolator,
            echoMix: outEcho,
            delayMix: outDelay,
            reverbMix: outReverb,
            flangerMix: outFlanger,
            distortionMix: 0
        )
        var incomingFrame = DeckAutomationFrame(
            gain: inGain,
            lowEQ: inLow,
            midEQ: inMid,
            highEQ: inHigh,
            filter: inFilter,
            lowIsolator: incomingLowIsolator,
            echoMix: 0,
            delayMix: 0,
            reverbMix: style == .filterDissolve
                ? Float(0.08 * oneBarGesture * (1 - terminalSettle))
                : 0,
            flangerMix: 0,
            distortionMix: 0
        )
        incomingFrame = MixAudibilityPolicy.incoming(
            incomingFrame, progress: p, layerStart: layerStart,
            bedReached: bedReached, handoff: handoff, style: style, bars: plan.bars
        )
        // Open upper-band space as soon as the new texture is established,
        // not several bars after the bass swap. This does not lower either
        // channel fader or touch the incoming track's terminal settlement.
        let texture = MagicMixAutomationMath.finesseProgress(p, start: layerStart, end: fullLevelStart)
        let incomingLevel = min(max(Double(incomingFrame.gain / max(targetGain, 0.01)), 0), 1)
        let space = texture * incomingLevel * (style == .loopOut ? 0.60 : 1)
        if !longLayer {
            outgoingFrame.highEQ = min(outgoingFrame.highEQ, source.high - Float(2.5 * space))
            outgoingFrame.midEQ = min(outgoingFrame.midEQ, source.mid - Float(1.25 * space))
        }
        // Carve the OLD record where the new one is actually audible. Raw
        // fader position alone overstated space needed for a filtered intro,
        // but understated the clash once both upper bands reached full level.
        // Gains and incoming terminal level remain untouched.
        let highPresence = space * pow(10, Double(min(incomingFrame.highEQ, 0)) / 20)
        let bodyPresence = space * pow(10, Double(min(incomingFrame.midEQ, 0)) / 20)
        // Long layers already trade shelves independently. Keep their shared
        // presence carve shallow so it cannot flatten that choreography into
        // another simultaneous high/mid swap. Timed vocal protection follows.
        outgoingFrame.highEQ = min(outgoingFrame.highEQ, source.high - Float((longLayer ? 2.5 : 4.0) * highPresence))
        outgoingFrame.midEQ = min(outgoingFrame.midEQ, source.mid - Float((longLayer ? 1.5 : 2.75) * bodyPresence))
        if let stems = plan.stemVocalHandover {
            let gains = stems.gains(at: p)
            outgoingFrame.stemVocalGain = gains.outgoing
            incomingFrame.stemVocalGain = gains.incoming
        } else if let arrangement = plan.vocalArrangement {
            let shaped = arrangement.shape(progress: p, source: source, outgoing: outgoingFrame, incoming: incomingFrame)
            outgoingFrame = shaped.outgoing; incomingFrame = shaped.incoming
        }
        if plan.percussionBridge {
            PercussionBridge.shape(progress: p, plan: plan, outgoing: &outgoingFrame, incoming: &incomingFrame)
        }
        plan.accent?.shape(progress: p, source: source, target: targetGain,
            outgoing: &outgoingFrame, incoming: &incomingFrame)
        return TransitionAutomationKeyframe(progress: p, outgoing: outgoingFrame, incoming: incomingFrame,
            permitsOutgoingCut: style == .dropSwitch && abs(p - handoff) <= bar / 64)
    }

    private static func sequentialFrame(progress p: Double, plan: TransitionPlan,
                                        source: DeckControls) -> TransitionAutomationKeyframe {
        let progress = min(max(p, 0), 1)
        let fadeOut = smooth(segment(progress, 0, 0.5))
        let fadeIn = smooth(segment(progress, 0.5, 1))
        let outgoing = DeckAutomationFrame(
            gain: lerp(source.gain, 0, fadeOut),
            lowEQ: source.low, midEQ: source.mid, highEQ: source.high,
            filter: source.filter, lowIsolator: source.lowIsolator,
            echoMix: 0, delayMix: 0, reverbMix: 0, flangerMix: 0, distortionMix: 0
        )
        let incoming = DeckAutomationFrame(
            gain: lerp(0, plan.performance.incomingTargetGain, fadeIn),
            lowEQ: 0, midEQ: 0, highEQ: 0, filter: 0, lowIsolator: 0,
            echoMix: 0, delayMix: 0, reverbMix: 0, flangerMix: 0, distortionMix: 0
        )
        return .init(progress: progress, outgoing: outgoing, incoming: incoming)
    }

    /// Descriptor screening consumes the actual control score, not its own
    /// approximation of the EQ choreography. Filter transfer curves, effects,
    /// phase and signal correlation remain the later PCM auditioner’s job.
    static func descriptorFrame(progress: Double, plan: TransitionPlan, source: DeckControls,
                                intensity: MagicMixIntensity, outgoing: MagicMixAuditionSlice,
                                incoming: MagicMixAuditionSlice) -> MagicMixAuditionFrame {
        let controls = frame(progress: progress, plan: plan, source: source, intensity: intensity)
        // Descriptors cannot synthesize an echo tail. Conservatively measure
        // the incoming alone after the cut; final PCM checks the actual tail.
        let sourceStopped = plan.handoff.sourceHasStopped(at: progress)
        var auditionFrame = MagicMixAuditionFrame(
            progress: progress, outgoing: outgoing, incoming: incoming,
            outgoingGain: sourceStopped ? 0 : controls.outgoing.gain, incomingGain: controls.incoming.gain,
            outgoingReferenceGain: source.gain, incomingReferenceGain: plan.performance.incomingTargetGain,
            outgoingLowDB: controls.outgoing.lowEQ + LowIsolatorMath.gainDB(for: controls.outgoing.lowIsolator),
            incomingLowDB: controls.incoming.lowEQ + LowIsolatorMath.gainDB(for: controls.incoming.lowIsolator),
            outgoingMidDB: controls.outgoing.midEQ, incomingMidDB: controls.incoming.midEQ,
            outgoingHighDB: controls.outgoing.highEQ, incomingHighDB: controls.incoming.highEQ
        )
        // The audition judges the low band against what the plan intends
        // (build 327/330): a breath's dip is programme, a record's own drop
        // in bass still counts. Read from the same channel LOW + isolator the
        // frame carries.
        if !plan.isEmergency {
            auditionFrame.plannedLowExpectation = MagicMixAutomationMath.plannedLowExpectation(
                outgoingLowDB: auditionFrame.outgoingLowDB, incomingLowDB: auditionFrame.incomingLowDB)
        }
        return auditionFrame
    }

    private static func blendWindow(for plan: TransitionPlan) -> (layerBars: Double, exitBars: Double) {
        // Build an actual musical relationship before the handoff: on a
        // 32-bar mix the incoming groove starts after four bars, and on a
        // 64-bar mix after eight. It reaches a restrained bed quickly, holds,
        // then rises to leadership only over the final phrase.
        let baseLayer: Double = plan.bars >= 64 ? 40 : plan.bars >= 32 ? 20 : 10
        let exitBars = plan.performance.outgoingExitBars
        switch plan.style {
        case .invisibleBlend:
            return (min(baseLayer * 1.65, Double(plan.bars) * 0.78), exitBars)
        case .mosaic:
            return (min(baseLayer * 1.48, Double(plan.bars) * 0.74), exitBars)
        case .layeredBlend:
            return (baseLayer * 1.35, exitBars)
        case .technoLayer:
            return (min(baseLayer * 1.55, Double(plan.bars) * 0.75), exitBars)
        case .dropSwitch:
            return (max(baseLayer * 0.70, 5), exitBars)
        case .echoCut, .brake, .backspin:
            return (max(baseLayer * 0.70, 5), exitBars)
        case .echoOut, .loopOut:
            return (baseLayer, exitBars)
        case .bassSwap, .filterDissolve:
            return (baseLayer, exitBars)
        }
    }

    private static func segment(_ value: Double, _ start: Double, _ end: Double) -> Double {
        min(max((value - start) / max(end - start, 0.000_001), 0), 1)
    }

    private static func smooth(_ value: Double) -> Double {
        value * value * (3 - 2 * value)
    }

    private static func lerp(_ start: Float, _ end: Float, _ amount: Double) -> Float {
        start + (end - start) * Float(min(max(amount, 0), 1))
    }
}
