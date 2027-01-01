import Foundation

extension Director {
  func tool(_ name: String, _ description: String, _ props: Object, _ required: [String]) -> Object {
    let schema: Object = [
      "type": "object", "properties": props, "required": required, "additionalProperties": false,
    ]
    if provider == .anthropic {
      return ["name": name, "description": description, "input_schema": schema]
    }
    return [
      "type": "function", "name": name, "description": description, "parameters": schema,
      "strict": false,
    ]
  }

  func tools(allowed: Set<String>?, includeWeb: Bool, hasMemory: Bool,
             exploration: LibraryExploration.Options? = nil, playbackAudio: Bool = false, mixPoints: Bool = false,
             dj: DJTurn? = nil, listener: Bool = true, hasAuditions: Bool = false) -> [Object] {
    func prop(_ type: String) -> Object { ["type": type] }
    let metered = dj?.spending != nil
    let strings: Object = ["type": "array", "items": prop("string"), "maxItems": 32]
    var filters: Object = [
      "query": prop("string"), "year_min": prop("integer"), "year_max": prop("integer"),
      "bpm_min": prop("number"), "bpm_max": prop("number"), "offset": prop("integer"),
      "limit": ["type": "integer", "minimum": 1, "maximum": 30],
    ]
    for field in LibraryField.allCases {
      filters[field.rawValue] = ["anyOf": [prop("string"), strings]]
    }
    let unit: Object = ["type": "number", "minimum": 0, "maximum": 1]
    // Repeated by four retrieval tools. List the shared dimension names
    // once in the stable DJ brief, keeping all numeric bounds and filters.
    let measured: Object = metered ? ["type":"object", "additionalProperties":unit] : [
      "type": "object", "additionalProperties": false,
      "properties": Dictionary(uniqueKeysWithValues: LibrarySoundIndex.traits.map { ($0, unit) }),
    ]
    filters["sound_min"] = measured
    filters["sound_max"] = measured
    var retrieval = filters
    if dj != nil { retrieval.merge(DJSearchSets.fields) { _, new in new } }
    var search = retrieval
    search["include_recent"] = prop("boolean")
    search["prefer"] = strings
    search["target_bpm"] = prop("number")
    search["sound"] = measured
    search["order_by"] = [
      "type": "string", "enum": ["relevance", "highest_rated", "least_played", "newest"],
    ]
    var connections = filters
    connections["seed_id"] = prop("string")
    connections["route"] = ["type": "string", "enum": MusicGraph.Route.allCases.map(\.rawValue)]
    connections["prefer"] = strings
    connections["sound"] = measured
    var browse = filters
    browse["field"] = ["type": "string", "enum": LibraryField.allCases.map(\.rawValue)]
    browse["matching"] = prop("string")
    let maximum = dj == nil ? 4 : DJTurn.maxTracks
    var choice: Object = [
      "ids": ["type": "array", "items": prop("string"), "maxItems": maximum] as Object, "reason": prop("string"),
      "set_plan": ["type": "string", "description": "Your plan for future selections. The listener can read it. An empty string clears it."],
      "queue_action": ["type": "string", "enum": ["append", "replace"],
                       "description": "Append after the existing queue or replace upcoming tracks in the order supplied. A playing blend finishes. A paused blend can be replaced immediately."] as Object,
      "notebook": prop("string"), "timing": ["type": "string", "enum": ["queued", "now"]],
      "mix_intents": MixIntent.schema,
      "handovers": [
        "type": "array", "maxItems": maximum,
        "items": ["type": "object", "required": ["id", "style"], "additionalProperties": false,
          "properties": ["id": prop("string"), "style": ["type": "string", "enum": ["automatic", "cut", "fade"]]] as Object] as Object,
      ] as Object,
      "introductions": [
        "type": "array", "maxItems": 4,
        "description": "One first-person introduction per ID in play order. Supply why_this_track as a brief off-air musical connection for the presenter. If the text relies on a specific preceding track, set after_id to its ID so a queue change can trigger a rewrite.",
        "items": ["type": "object", "additionalProperties": false, "required": ["id", "text", "presenter", "guests"],
                  "properties": RadioLineup.schema.merging([
                    "id": prop("string"), "text": prop("string"), "why_this_track": prop("string"),
                    "after_id": prop("string")]) { first, _ in first }] as Object,
      ] as Object,
    ]
    let auditions = dj != nil && (mixPoints || hasAuditions || (canSendClips && playbackAudio))
    if auditions { choice["use_auditions"] = TransitionAudition.useSchema }
    if let dj {
      choice.removeValue(forKey: "introductions")
      if mixPoints { choice["use_passages"] = DeckPassage.use }
      choice["reason"] = ["type": "string", "description": "Listener chat for this choice. Share the musical idea behind the change when useful, including on refills."]
      DJTurn.addWorkFields(to: &choice, schedule: dj.canSchedule || metered, metered: metered)
    }
    if web && beatportDiscovery {
      choice["beatport_url"] = ["type": "string",
        "description": "Optional public Beatport track URL found by web search for a recording missing from the library. Opens in a browser."]
    }
    var t = [
      listTool(retrieval, analysis: dj != nil && hasMemory),
      tool("preview_transition",
        "Preview an automatic transition in play order using cached analysis. Try mix_intents for either ID and revise them. This changes nothing. Include final directions in choose_tracks.",
        ["from": prop("string"), "to": prop("string"), "mix_intents": MixIntent.directions(includingFX:false)], ["from", "to"]),
      tool(
        "browse_library",
        "Look up actual metadata names and eligible track counts, optionally within track filters. field is the column to count. matching searches its names. For example, browse artist within genre Techno. Pages report distinct_values and next_offset. Names alone cannot be queued.",
        browse, ["field"]),
      tool(
        "search_library",
        "Rank all eligible tracks before paging. query requires every word in the combined metadata. Named field filters match text within that field. Arrays mean OR within a field, separate filters mean AND. prefer is a list of optional metadata phrases. target_bpm and sound are soft targets. sound_min and sound_max require measurements in range. All sound values run from 0 to 1. order_by breaks relevance ties. Missing measurements earn no credit. Results include total_matches, tracks with IDs, and next_offset when more exist. Set include_recent only for a named repeat.",
        search, []),
      tool(
        "explore_connections",
        "Explore musical neighbors of a known recording. Routes: explore mixes evidence, notebook follows saved directed pairs, related follows credits, tags and artists, sound compares local audio, detour crosses genres. Supports search filters, prefer, sound, offset and limit.",
        connections, ["seed_id"]),
      tool(
        "inspect_tracks",
        "Compare up to four tracks from search results or the currently playing track. Returns saved recording notes and measured audio characteristics, with 4/4 analysis when available and local samples otherwise.",
        ["ids": ["type": "array", "items": prop("string"), "minItems": 1, "maxItems": 4]], ["ids"]),
      tool(
        "choose_tracks",
        dj != nil ? "Program up to \(maximum) eligible IDs in order. From pause, start a requested set with timing now (default for replacement). Use queued to leave it paused. During playback use now only for an immediate change. Use reason for listener chat. Use reply to keep the queue. Each supplied mix_intents entry replaces that track’s directions." :
        "Choose eligible library or offered queue IDs in play order. Use timing now for an immediate listener request, otherwise queued. An empty list means no match. Give a short reason. Automatic uses the Mac’s mixer. Fade and cut avoid overlap.",
        choice, dj == nil ? ["ids", "reason", "notebook", "introductions"] : ["ids"]),
    ]
    if hasMemory {
      t.append(
        tool(
          "recall_notes",
          "Search your long-term music notes by words in their key, text, tags or source, or by attached track IDs. An empty search shows recent notes. Only the eligible_tracks results can supply new playable IDs.",
          ["query": prop("string"), "track_ids": strings, "offset": prop("integer")], []))
      t.append(
        tool(
          "save_note",
          "Create or replace one durable note under a key of your choice. Replacement updates the entire note. Use descriptive tags and a specific source. Attach known track IDs when useful. The listening and preserve tags give a note priority for its recordings. The play-next tag with two IDs in order saves a directed musical connection.",
          [
            "key": prop("string"), "text": prop("string"), "source": prop("string"),
            "tags": strings, "track_ids": strings,
          ],
          ["key", "text", "source"]))
    }
    if dj != nil { t.append(regionTool) }
    if dj != nil && mixPoints { t += [findPassagesTool,comparisonTool(audio:canSendClips && playbackAudio)] }
    if let dj { t += djTools(filters: filters, memory: hasMemory, schedule: dj.canSchedule || metered,
                             listener: listener || metered, auditions: auditions, metered: metered, passages: mixPoints) }
    if let dj, !dj.spoken, dj.recordingReview == nil, dj.inbox?.canPublish == true {
      t.append(tool("post_chat","Post a short message to the listener now and keep working. Combine with other tool calls. For a future musical moment use chat_cues.",
        ["message":["type":"string","maxLength":400] as Object],["message"]))
    }
    if listener, dj?.playedSet != nil { t += notebookTools }
    if let dj, mixPoints {
      if listener, hasMemory, dj.recordingReview == nil {
        t.append(tool("set_studio","Edit a finished local multitrack by recording ID from review_performance. inspect pages through sections and versions. open a section (1-based) or saved recipe into a fresh draft. save a named version from the original or a prior version. Supply start_seconds and either a prepared passage or deck and gain (0–1, 6 = shared FX). end_seconds defaults to the end. Use original times. Append at duration. Save only at the listener's request. No live changes. Export from Recordings.",
          ["action":["type":"string","enum":["inspect","open","save"]] as Object,
           "recording":prop("string"),"section":prop("integer"),"offset":prop("integer"),"version":prop("string"),
           "recipe":prop("string"),"name":prop("string"),"start_seconds":prop("number"),"end_seconds":prop("number"),
           "passage":prop("string"),"deck":prop("integer"),"gain":prop("number")],["action","recording"]))
      }
      t += passageTools(audio: canSendClips && auditions && playbackAudio, live: dj.deckControl != nil, stems: dj.stems != nil)
      if dj.stems != nil {
        t.append(tool("request_stems",
          "Prepare one version locally for id or ids. Reuse its cache. Optional start_seconds and seconds select a window. sam_audio requires both and a target description. Repeat with check_only to query.",
          ["id":prop("string"),"ids":["type":"array","items":prop("string"),"maxItems":StemAllowance.capacity] as Object,
           "model":["type":"string","enum":["default","original"] + StemSet.Model.allCases.map(\.rawValue)] as Object,
           "target":prop("string"),"start_seconds":prop("number"),"seconds":prop("number"),
           "check_only":prop("boolean")],[]))
      }
      t.append(stemComparisonTool(audio:canSendClips && auditions && playbackAudio))
    }
    if canSendClips && auditions && playbackAudio {
      t.append(auditionTool(mixPoints: mixPoints))
      if mixPoints {
        t.append(tool("find_loop_sources",
          "Find gridded DJ tools and stems near the overlap tempo. Use the outgoing BPM as target_bpm. Results supply IDs for the loop field in audition_transition. The player checks the exact passage during audition.",
          ["target_bpm": ["type":"number","minimum":40,"maximum":300] as Object,"query":prop("string")],["target_bpm"]))
      }
    }
    if metered {
      t.append(tool("read_result","Retrieve original JSON by local_result number this turn. identical_to_local_result means the tool ran again and returned exactly the same data.",
                    ["result":prop("integer")],["result"]))
    }
    if listener, let dj, !dj.playing, dj.startOpening != nil {
      var fields: Object = ["id":prop("string"),
        "next_id":["type":"string","description":"Reserve the second eligible track. Check next_start.opening_reservation for seconds_left before automatic backup takes over. Ending this turn also releases the hold. Omit with use_passages."]]
      if mixPoints {
        fields["use_passages"] = DeckPassage.use
        fields["start_at_cue"] = ["type":"boolean","description":"Start directly at the first prepared cue. Default plays from the beginning."]
      }
      if dj.openingClock != nil {
        t.append(tool("reserve_opening","For a requested live set only. Select a playable first track as a fallback at the deadline. Replace by calling again. Optional reason asks the listener for 3 extra minutes once. Only the listener can grant time. Start earlier with start_opening.",
          ["id":prop("string"),"reason":["type":"string","maxLength":200] as Object],["id"]))
      }
      t.append(tool("start_opening","Start an eligible track for a requested new set. Optional use_passages prepares the linked opening before playback and queues its other leads automatically. Replaces a paused set. Continue planning in this turn. Never for a question, a preview or a request to prepare for later.",
                    fields,["id"]))
    }
    if playbackAudio && canSendClips { t.append(listenTool) }
    if let dj, dj.recordingReview == nil {
      t.append(tool("tool_help","Optional local reference for unfamiliar tools. Request up to four names together for usage, examples and edge cases. No playback or audio. You can call any tool directly.",
        ["tools":["type":"array","minItems":1,"maxItems":DJToolHelp.limit,"items":prop("string")] as Object],["tools"]))
    }
    if dj?.recordingReview != nil {
      t = t.filter { RecordingReview.tools.contains($0["name"] as? String ?? "") }
      t.append(tool("reply","Return the report to the listener.",["message":prop("string")],["message"]))
    }
    if let allowed { t = t.filter { allowed.contains($0["name"] as? String ?? "") } }
    if let exploration {
      t += [regionTool,findPassagesTool]
      t += explorationTools(filters: filters, audio: canSendClips && exploration.audioSeconds > 0)
    }
    if canSendClips && (playbackAudio || (exploration?.audioSeconds ?? 0) > 0) {
      t = AudioComparison.Batch.reportingTools(t)
    }
    if access == .account && provider == .openAI {
      t = [
        [
          "type": "namespace", "name": "radio",
          "description": "Search the listener's music library and program the station.", "tools": t,
        ]
      ]
    }
    if includeWeb && dj?.recordingReview == nil { t.append(webSearchTool) }
    return t
  }
  var webSearchTool: Object {
    provider == .openAI ? ["type": "web_search"]
      : ["type": "web_search_20250305", "name": "web_search", "max_uses": 2]
  }
}
