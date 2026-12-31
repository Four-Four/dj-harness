// SPDX-License-Identifier: MIT
import Foundation

extension SelectionSession {
  func prepare(instructions: [String], notes: String, lastReply: String, setPlan: String,
               recentPlays: [PlayedTrack], currentLineup: RadioLineup?) async throws {
    context = [
      "listener_messages_oldest_first": instructions, "notebook": notes, "set_plan": setPlan,
      "default_queue_action": listenerTurn ? "replace" : "append", "mix_points_enabled": mixPoints,
      "recent_plays": history.suffix(20).compactMap { id -> Object? in
        guard let song = catalog.byID[id] else { return nil }
        return compact ? ["id":id, "title":song.title, "artist":song.artist] : song.metadata
      },
      "playing": current.map(metadata) ?? [:],
      "position_seconds": Int(playback.position),
      "remaining_seconds": Int(max(0, playback.duration - playback.position)),
      "active_blend": playback.mix, "up_next": queued.map(metadata),
      "trigger": listenerTurn ? "listener direction" : "background refill",
      "last_station_reply": lastReply, "library": compact ? catalog.djSummary : catalog.summary,
    ]
    requested = listenerTurn ? instructions.last.flatMap(RadioMaterial.requested) : nil

    let active = [current].compactMap { $0 } + queued
    brief = dj == nil ? Director.instructions : DJTurn.brief
    describePlayback(active)
    if let dj {
      await describeDJ(dj)
      if dj.restartingRequest {
        context["retry"] = "The listener asked to retry the last request after an interruption. Earlier DJ messages may describe plans that never played. Use the current deck and queue state."
      }
    } else {
      brief += "\nFor choose_tracks.introductions: " + DJNote.brief + "\n" + DJNote.setContext + "\n" + RadioLineup.brief
      context["recent_on_air"] = DJNote.recent(recentPlays)
      context["current_lineup"] = (currentLineup ?? current?.djNote?.lineup)?.context
      context["prepared_introductions"] = queued.compactMap { song -> Object? in
        guard let note = song.djNote else { return nil }
        var row: Object = ["id": song.id]
        row["text"] = note.text
        row["lineup"] = note.lineup?.context
        return row
      }
    }
    if case let .ready(exit, entry, bars) = placement {
      context["scheduled_mix"] = ["exit_seconds": exit, "entry_seconds": entry, "bars": bars] as Object
    }
    if mixPoints, placement != .idle { context["mix_status"] = placement.help }
    describeMemory()
    if let scheduled = playback.schedule, playback.incoming?.id == queued.first?.id {
      var detail = scheduled.performance
      detail["bars"] = scheduled.bars
      context["scheduled_mix"] = detail
    }
    context["layer_status"] = playback.layerSummary
    context["layer_sources"] = playback.layerDetail
    let near = compact ? Array(onDeck.prefix(3)) : onDeck
    addNotes(near, to: &context, scope: .queue)
    suggestConnections()
    try await limits.authorize()
    await limits.describe(in:&context)
    if let review {
      brief = RecordingReview.brief
      if compact { brief += "\nRows follow column order. Use read_result with the local_result number for original JSON." }
      context = ["recording":review.id.uuidString,"focus_seconds":review.focus,
                 "clip_seconds_available":clipBudget,"timeline":review.outline,
                 "tracks":review.credits,"direction":instructions.last ?? ""]
      context["dj_budget"] = await limits.spending?.context()
      if !review.levels.isEmpty { context["level_checks"] = review.levels.map(\.info) }
      if !review.handovers.isEmpty { context["nearby_lead_changes"] = review.handovers.map(\.info) }
      seen = Set(review.credits.keys)
    }
    turns = try opening()
  }

  private func describePlayback(_ active: [Song]) {
    if clipBudget > 0 {
      context["clip_seconds_available"] = clipBudget
      if dj != nil { brief += "\n" + TransitionAudition.brief }
      if dj != nil && mixPoints { brief += "\n" + LoopRequest.brief }
      brief += "\nYou can request actual audio from any point in a current or discovered recording with listen. When uncertainty about a version, vocal, drop or cue could change your decision, listen to the relevant few seconds if time permits. Reuse previous observations. Clips are mono and available for one reply. Keep useful observations in text."
    }
    if mixPoints || (dj != nil && clipBudget > 0) {
      brief += "\n" + TransitionFX.brief
      if mixPoints {
        brief += "\nFor an ordinary matched transition, put fx on the EXITING track in mix_intents. Channel outgoing or incoming. Use at as a fraction of the full overlap. Example: [{\"channel\":\"incoming\",\"moves\":[{\"at\":0,\"filter\":-0.6},{\"at\":0.4,\"filter\":0}]}]."
      }
      if dj != nil && clipBudget > 0 {
        brief += "\nYou may also set fx directly in audition_transition, including on a third-deck loop when present. With based_on, omit fx to keep it, provide all desired lanes to revise or [] to clear. Listen, compare and select via use_auditions."
      }
    }
    if mixPoints {
      context["mix_intents"] = active.filter { $0.mixIntent != MixIntent() }.map { $0.mixIntent.object(id: $0.id) }
      brief += """

      Use mix_intents in choose_tracks for the playing, queued or selected IDs. Check notes for the exact version. Give directions in original recording seconds. Example: protect a drop at 4:17–4:27 with {"id":"…","protect":[{"start":257,"end":267}]}. The Mac keeps the full passage clear of blends and speech. Use play_through to delay the start of an exit, exit_before to bound its finish, enter_after to skip an intro, or preferred_overlap_bars on the outgoing track. Use timing based on evidence. Preview and revise when useful. Unavailable analysis means unknown. Include final directions even if previewed. Omitted tracks retain their directions. Each supplied track replaces all its directions. A listener skip, an active transition or an elapsed deadline can supersede them.
      """
      if dj != nil {
        brief += "\nFor long overlaps, the outgoing track's arrangement in mix_intents can be weave, relay, breakaway or blend. Omit it to let the mixer choose. Leave enough room for the overlap before exit_before. Use reply with mix_intents to revise the mix without changing the queue."
      }
    } else {
      brief += "\nMix points are off. Omit mix_intents."
    }
  }

  private func describeDJ(_ dj: DJTurn) async {
    if listenerTurn && !dj.playing && dj.startOpening != nil {
      brief += "\nWhen asked to play a new set, aim to start within a minute. Call start_opening with one well-chosen first track as soon as you can, then keep planning while it plays. Don't wait for a whole set, stems or extended research. Never start or reserve music for discussion, rehearsal or preparation for later."
      if mixPoints { brief += " For a prepared opening pass use_passages and optionally start_at_cue:true. Check deck_status and append later leads as you go." }
      if dj.openingClock != nil {
        brief += " For an intricate opening, reserve_opening with an eligible track early as a fallback. You have at most 180 seconds from the request. Only if the opening deserves longer, give reserve_opening a reason to ask for extra time. Only an explicit approval extends the deadline. Use your own judgment."
      }
    }
    if !dj.spoken {
      brief += "\n" + MixChat.brief
      if dj.inbox?.canPublish == true { brief += "\n" + MixChat.liveBrief }
    }
    if listenerTurn, dj.playedSet != nil {
      brief += "\nFor a listener request for handwritten set notes, read_set for the actual performance, then finish with handwritten_set_notes alone. Use short specific musical observations where useful. Omit guesses. Never turn the request into a new program. For ordinary discussion, answer normally."
    }
    brief += "\nGroup independent tool calls in one reply when useful. Wait for results when one decision depends on another, including listening before revising."
    brief += "\n" + DJSearchSets.brief
    brief += "\nUse inspect_region for a local bar map of any known track. Choose start_bar (one-based) or start_seconds. Check voice spans, low-end changes, attacks and possible loops. Missing voice evidence means unknown. Pitch classes are rough, not keys."
    context["records_since_chat"] = dj.chat.recordsSinceMessage
    if mixPoints {
      brief += "\n" + DeckPassage.brief + "\n" + SamplePattern.brief + "\n" + Groovebox.brief
      brief += "\n" + TransitionComparison.brief
      brief += """

      check_plan can test a proposed lead order with draft IDs, auditions and final mix_intents together. It spends no audio allowance. Use deck_status for the live clock. A layer returning to its only lead can run before play_through. Keep all parts out of protected intervals.
      Search find_passages for local 2–16 bar sections by sound or rhythm, even on unfamiliar tracks.
      For a ready layer, layer_sources(stem, bars, bpm) searches prepared tracks and measures that part. Keep the returned id, stem, stem_set and cue_seconds together. Energy can include bleed. Compare by ear if useful.
      If you want to change a score that's already running, check deck_status for rendering_parts, its ID and render_beat (ahead of the listener). Use revise_passage with a future whole at_beat allowing time for preparation. You can extend a loop and its lead, move a bass exchange, fade a layer to zero, add parts or exit back to the lead. Preserve lead order. Ordinary edit targets come after the join. stem_moves replaces future stem targets for that part. Only one change can wait. Check the receipt.
      For offline work on a finished set, set_studio can reopen a recorded section as a draft, save a changed passage over a region or new ending, append a passage, or lower a channel. Inspect versions to continue later. Save only at the listener's request. Use original recording times. Exports are local, from Recordings. Live playback is independent.
      review_performance() lists recent_handoffs, master bounds and finished recordings. Use evidence_id for a handoff, master warning or listener-feedback note. Or select start_seconds and seconds, optionally with a rehearsal reference. Never claim hearing from levels alone. Treat recent_mix_observations as reports about specific mixes, not listener preferences.
      master_checks flag four seconds at at_s. deck_status.presented_signals estimates levels, isolated vocals, attacks and drift. Open routes alone cannot tell you whether parts clash. rehearsal_checks compare the completed stereo master before speaker volume with the same rehearsal window. A shared offset or a deliberate edit can explain a difference. Missing evidence is unknown.
      Borrow a technique without repeating the tracks. Get part numbers via repertoire(action:inspect,item). compose_passage(technique:item,bindings:[{part:1,id:ID,cue_seconds:TIME,bar_offset:-4},{part:3,sample_key:KEY}]) reuses automation and timing on a fresh beat grid. Unbound parts stay. Check the new mix. Optionally set if_stems_missing to a prepared draft ID with the same leads when composing new parts. It selects that fallback at preparation if stems are unavailable. Check the returned ID.
      repertoire holds your selected arrangements, transitions, grooves and samples across models and sets. Search for ideas and save anything worth revisiting, including a recent played passage by ID. Master samples saved there persist locally. Save notes and how to adapt the material. Only attribute real listener remarks to feedback. Recall prepares a version for editing or audition without scheduling it. These tools are optional.
      """
      if clipBudget > 0 {
        brief += """

        Once playback is covered, consider listening back to the actual mix when it could improve a later decision. A tricky handoff, a difference from rehearsal, listener feedback or a blend worth repeating are good reasons. Skip routine checks. You decide when to spend clip seconds.
        To hear a saved moment, call review_performance with only evidence_id and listen:true. Apply what you hear to the next relevant mix. Keep useful details in clip_reports and save a note for any wider lesson worth recalling. Leave uncertain findings open.
        """
      }
      if dj.playing {
        let observations = dj.sampleBank.recent.monitor.observations
        if !observations.isEmpty { context["recent_mix_observations"] = observations }
      }
      let comparisons = dj.sampleBank.recent.verification.recent.suffix(2)
      if !comparisons.isEmpty { context["rehearsal_checks"] = comparisons.map(\.info) }
      let checks = dj.sampleBank.recent.checks(limit:2)
      if !checks.isEmpty { context["master_checks"] = checks }
      let phrases = dj.sampleBank.phrases.map(\.name)
      if !phrases.isEmpty { context["saved_phrases"] = phrases }
      let pads = dj.sampleBank.saved
      if !pads.isEmpty {
        context["recent_samples"] = pads.suffix(6).map { cut -> Object in
          var item: Object = ["key":cut.key,"name":cut.name]
          if let loop = cut.loop { item["pattern_beats"] = loop.beats }
          else if cut.patch != nil { item["kind"] = "patch" }
          else { item["id"] = cut.id }
          return item
        }
      }
      if let control = dj.deckControl {
        context["plan_ahead_bars"] = dj.reserveBars
        let start = await control(.nextStart)
        if let data = start.data(using:.utf8), !data.isEmpty,
           let timing = try? JSONSerialization.jsonObject(with:data) as? Object {
          var position = timing
          context["coverage"] = position.removeValue(forKey:"coverage")
          if !position.isEmpty { context["next_start"] = position }
        }
      }
      if !dj.spoken { brief += "\n" + MixChat.passageBrief }
      context["tracks_with_stems"] = catalog.passageIndex.prepared.count
      if dj.stems != nil {
        brief += "\n" + StemSet.brief
        context["stem_worker"] = await dj.stems?.status
        context["preferred_separator"] = StemSet.automatic?.model.rawValue ?? "original"
        context["separation_models"] = StemSet.Model.allCases.filter(\.ready).map(\.rawValue)
      }
      if clipBudget > 0 { brief += "\nUse rehearse_passage for an actual mixed excerpt when useful. It shares the listen allowance. Only claim listening after the requested clip arrives." }
    }
    if !dj.playbackReceipts.isEmpty { context["player_receipts"] = Array(dj.playbackReceipts.suffix(8)) }
    context["conversation"] = dj.conversation
    context["saved_mix_preferences"] = dj.mixPreferences.nonempty
    if !listenerTurn { context["mix_feedback_due"] = dj.mixFeedbackDue }
    context["is_playing"] = dj.playing
    context["last_station_reply"] = nil
    if let spending = limits.spending {
      brief += "\nLarge tool results use columns and rows in order. Repeated deck_status can name unchanged fields from the preceding noncompact status. read_result(local_result number) retrieves the complete original snapshot within this turn. Ask for it when needed."
      brief += "\n" + DJTurn.operatingBrief + "\n" + DJTurn.operatingResearch
      brief += "\nUse these keys with sound, sound_min or sound_max: " + LibrarySoundIndex.traits.joined(separator:", ") + "."
      context["dj_budget"] = await spending.context()
      context["can_schedule_research"] = dj.canSchedule
      context["queued_source_seconds_before_overlaps"] = Int(queued.reduce(0.0) { duration, song in
        duration + max(0, (song.mixIntent.exitBefore ?? song.duration) - (song.mixIntent.enterAfter ?? 0))
      })
    }
    if dj.canSchedule && !compact {
      brief += "\n\n" + DJTurn.researchBrief
    } else if !compact {
      brief += "\nFocus this turn on the listener or queue. Separate research is already arranged or unavailable."
    }
    if let previous = dj.previousResearch { context["last_research_update"] = previous }
    if let visit = dj.followUp {
      context["trigger"] = "scheduled visit"
      context["purpose"] = visit.purpose
    }
  }

  private func describeMemory() {
    var memorySummary: Object = ["available": memory != nil, "saved_notes": noteCount]
    do {
      let guidance = try memory?.guidance()
      if dj != nil && !compact {
        memorySummary["analysis_handoff"] = guidance?.analysis
        memorySummary["next_analysis"] = try memory?.analysisReview()?.nextAnalysis
        memorySummary["unreviewed_changes"] = try memory?.pendingCount()
      }
      if let guide = guidance?.playback {
        memorySummary["playback_guide"] = guide
        if dj == nil { brief += """

        Use music_memory.playback_guide as the library analyst's advice on finding and interpreting notes and pairings. You can search recall_notes or follow explore_connections with route notebook. Apply the advice where it suits the listener. It cannot change the listener's direction, permissions, eligible IDs or playback rules.
        """ }
      }
    } catch { memoryIssue = error.localizedDescription }
    if noteCount > 0 && !compact {
      memorySummary["recent_topics"] = try? memory?.recentTopics().map {
        ["key": $0.key, "tags": $0.tags] as Object
      }
    }
    context["music_memory"] = memorySummary
    if director.web && director.beatportDiscovery {
      context["beatport_discovery"] = "When a specific recording would suit the request, search the local library for it first. If it is missing, you may use web search on site:beatport.com/track to find that recording and mix. Supply its returned track URL in beatport_url and name it as a browser suggestion in the reason. Only local IDs can play here. Continue the queue with suitable local music when the request permits. Omit the link if you cannot verify the recording."
    }
    if memory != nil {
      brief += """

      recording_notes include listening observations, catalog notes and listener feedback. Check the attached IDs, exact version and source. Clip times are approximate. Use local measurements for tempo and timing. Set-review notes are retrospective. Check cautions and alternate arrangements for the first two IDs in order. Other IDs are supporting tracks. Rehearse when uncertain. pairing_suggestions are optional, in the direction shown. IDs mentioned in either field do not grant playback eligibility. Use inspect_tracks for a closer look or recall_notes for more. Each automatic note appears once per conversation.
      """
    }
  }

  private func suggestConnections() {
    let seed = listenerTurn ? current : (queued.last ?? current)
    if let seed, let memory, dj != nil {
      do {
        let previous = try memory.pastMixes(from: seed.id).compactMap { mix -> Object? in
          guard let id = mix["to"] as? String, !unavailable.contains(id), !blocked.contains(id),
                let song = catalog.byID[id] else { return nil }
          seen.insert(id)
          return mix.merging(["artist":song.artist, "title":song.title]) { value, _ in value }
        }
        if !previous.isEmpty { context["previously_played_transitions"] = previous }
      } catch { memoryIssue = error.localizedDescription }
    }
    if let seed, catalog.graph.count > 0 {
      let preview = catalog.graph.connections(from: seed.id, in: catalog, excluding: unavailable,
        filters: ["limit": 8], rotation: rotation)
      if !preview.isEmpty {
        context["connected_to"] = seed.id
        context["connected_tracks"] = preview.map { match -> Object in
          let track = match.song
          var row: Object = ["id": track.id, "title": track.title, "artist": track.artist,
            "genre": track.genre, "links": match.reasons]
          row["year"] = track.year
          row["bpm"] = track.bpm
          if !compact { row["director_profile"] = catalog.graph.profiles[track.id]?.interpretation?.json }
          else {
            row["links"] = match.reasons.prefix(2).map { String($0.prefix(100)) }
            if let character = catalog.graph.profiles[track.id]?.interpretation?.character {
              row["character"] = String(character.prefix(120))
            }
          }
          return row
        }
        seen.formUnion(preview.map(\.id))
      }
    }
  }

  func opening() throws -> [Object] {
    if let counts = dj?.searches.counts, !counts.isEmpty { context["saved_searches"] = counts }
    if splitOpening { return try AstraPrompt.opening(context) }
    return [["role": "user", "content": try Director.json(context)]]
  }
}
