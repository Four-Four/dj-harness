// SPDX-License-Identifier: MIT
import Foundation

/// Only return documentation for tools offered on THIS exchange. Never look up
/// a user file, execute an example, or change the cached tool definitions.
enum DJToolHelp {
  static let limit = 4

  static func lookup(_ args: Object, tools: [Object], audio: Bool) throws -> String {
    guard let requested = args["tools"] as? [String], (1...limit).contains(requested.count) else {
      return "Supply tools as an array of one to four available tool names."
    }
    let functions = tools.flatMap { tool in
      (tool["type"] as? String == "namespace" ? tool["tools"] as? [Object] : nil) ?? [tool]
    }
    var result = [String:String]()
    let available = Set(functions.compactMap { $0["name"] as? String })
    let clips = audio && available.contains("listen")
    for raw in requested {
      guard raw.utf8.count <= 80 else { return "Use short tool names from this turn." }
      let name = raw.hasPrefix("radio.") ? String(raw.dropFirst(6)) : raw
      guard let tool = functions.first(where: { $0["name"] as? String == name }),
            let summary = tool["description"] as? String else {
        result[raw] = "Unavailable on this turn."
        continue
      }
      result[name] = detail(name, available: available, audio: clips) ?? summary
    }
    return try Director.json(result)
  }

  private static func detail(_ name: String, available: Set<String>, audio: Bool) -> String? {
    switch name {
    case "search_library", "list_tracks": return DJSearchSets.toolHelp
    case "inspect_region", "find_passages":
      return "Use find_passages for 2, 4, 8 or 16 bars with a sound or rhythm. Use inspect_region for a bar map by 1-based start_bar or start_seconds. Check voice spans, low-end changes, attacks and possible loops. Missing voice data means unknown. Pitch classes are rough."
    case "inspect_tracks", "explore_connections":
      return "Inspect the exact version before relying on an old cue. Check source, direction and IDs on paired notes. In set reviews the first two IDs are the transition in order. Others are supporting tracks. A saved connection alone does not grant playback eligibility."
    case "set_studio":
      return "Only save on listener request. Use recording IDs from review_performance. Inspect sections and versions, then open a section as a fresh draft. Save a new version against original recording times, or append at duration. Export from Recordings. Live playback is independent."
    case "choose_tracks", "reply":
      guard available.contains("compose_passage") else { return nil }
      return """
        Use choose_tracks for new lead IDs and reply to leave the queue alone. Include final mix_intents, even if previewed. Each supplied ID replaces all its directions. Omitted IDs retain theirs. Use original track seconds. For example {"id":"ID","protect":[{"start":257,"end":267}]} keeps a drop clear. Set play_through for earliest exit, exit_before for latest finish, enter_after to skip an intro. Set preferred_overlap_bars and arrangement on the outgoing track. For pair FX put fx there with outgoing or incoming channel and at as a fraction of the overlap. For example [{"channel":"incoming","moves":[{"at":0,"filter":-0.6},{"at":0.4,"filter":0}]}].
        """ + "\n" + TransitionFX.brief
    case "listen" where !audio: return "No remaining audio allowance."
    case "audition_transition", "find_loop_sources":
      guard audio else { return "No remaining audio allowance." }
      let loop = available.contains("find_loop_sources") ? "\n" + LoopRequest.toolHelp : ""
      return TransitionAudition.toolHelp + loop + "\n" + TransitionFX.brief
    case "sample_bank":
      return SamplePattern.toolHelp + (audio ? "\nUse hear_key for audio. With repeat_beats hear up to a second either side of the repeat. Use solo_lanes or mute_lanes on a pattern." : "")
    case "groovebox": return Groovebox.toolHelp
    case "compose_passage": return DeckPassage.toolHelp
    case "request_stems": return StemSet.toolHelp
    case "compare_stems", "layer_sources":
      return """
        Keep id, stem, stem_set and cue_seconds from layer_sources together. Use stem_set on a part, sample or stem_moves for a four-part set. Stay inside its time window. For compare_stems use cue_seconds as start_seconds. Compare at the same cue with choices [{"stem":"vocals"},{"stem":"vocals","stem_set":"RETURNED_KEY"}], or override id and start_seconds on each choice. A strong signal can include bleed.
        """ + (audio ? " Use listen:true for level-matched excerpts. Very quiet sources have limited boost." : "")
    case "compare_transitions":
      return TransitionComparison.toolHelp + (audio ? " Use listen:true for matched mono RMS. Budget seconds × variants." : "")
    case "deck_status", "arrange_set", "schedule_passage":
      return """
        Check next_start for the first safe source beat or bar after release and tempo recovery. Allow preparation time if moving. coverage.continuous_bars counts arranged music, including solo bars, to the first break. first_gap_bars estimates its size.
        recent_layers covers the last three leads. overlap_s counts contributing leads together. layer_outside_overlap_s counts independent layers outside transitions. sampler_s, loop_s, fx_s, isolated_stem_s and stem_moves_s (per part away from unity or with sends) can overlap. untouched_s is solo time with neutral controls. Long solo runs can be intentional.
        coverage.stem_watches lists automatically watched pending scores. seconds_to_render estimates time before the first cue, absent for unlinked scores. Check stem_updates for new sets. Read compose_passage with based_on and full:true, then edit that ID with stem_moves or new parts. Keep the lead order. Recheck the clock and schedule the revised ID only if preferred. No need to cancel the original.
        \(DeckPassage.leadStemHelp)
        Only one pending passage can start on a track. Combine its body and exit. arrange_set can link up to four sections. join sets a safe cue after the previous section. Use schedule:true on the current queue, with append_ids to extend through its last lead. For a running score use revise_passage. Confirm receipts.
        """
    case "revise_passage":
      return "Get rendering_parts and render_beat from deck_status. Choose a future whole at_beat with preparation time. Targets follow the join. Preserve lead order. stem_moves replaces future targets for that part. Only one change can wait. Check the receipt. If the cue has passed choose a later phrase or let it play."
    case "shape_delay":
      return "For a throw, anchor echo at zero, raise it for one syllable and close the send. Change feedback and feedback_filter inside the ringing repeats. Negative filter cuts highs, positive cuts lows. Allow time before the passage ends. For a specific beat automate moves in advance."
    case "check_handoff", "rehearse_passage":
      return """
        Compare the same window with and without a suspect part using 1-based solo_parts or mute_parts. Solo preserves duck triggers, mute removes them. Inspect both sides of a switch and the busiest sustained section. handoff_checks and layer_checks describe settings. rendered_attacks can include other instruments. Midrange overlap is measured before shared returns. possible_gaps is before tails. window_check repeats a cached full-mix check after a draft edit. Measurements alone cannot prove a clash.
        """
    case "review_performance":
      return """
        Use evidence_id alone for a recent handoff, a master warning or listener feedback. master_checks mark four seconds at at_s. close_attacks counts repeated peak pairs in the master. One kick can produce both peaks. Compare sources before changing timing. rehearsal_checks compare the finished stereo master before speaker volume with the same rehearsal window. Offsets and intentional edits can explain differences. Recent observations concern specific mixes and do not set preferences.
        """ + (audio ? " Add listen:true to hear the saved moment and use clip_reports to preserve what you heard." : "")
    case "repertoire":
      return """
        Save an arrangement, audition, pad or recent played passage by ID. Save a rhythm with groove_only:true. Use inspect for part numbers. Adapt with compose_passage using {"technique":"ITEM","bindings":[{"part":1,"id":"ID","cue_seconds":64,"bar_offset":-4},{"part":3,"sample_key":"PAD"}]}. Unbound parts remain. Recall prepares a draft without scheduling it. Only attribute real listener remarks to feedback.
        """
    default: return nil
    }
  }
}
