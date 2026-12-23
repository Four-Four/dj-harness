import Foundation

/// A DJ turn can span many stateless Responses calls. Keep reference data at
/// user priority. Only the app's own instructions belong in a developer message.
/// https://developers.openai.com/api/docs/guides/prompt-caching
enum AstraPrompt {
  // Two reusable user messages. The moving playhead, next action, and budget
  // stay after both so a refill can reuse an unchanged library and set.
  static func opening(_ context: Object) throws -> [Object] {
    var live = context
    var collection = Object()
    var station = Object()
    if var library = live.removeValue(forKey: "library") as? Object {
      // The graph and the measurement index can change in the background.
      for field in ["connections", "measured_track_counts", "measured_percentiles", "sound_index_ready"] {
        live[field] = library.removeValue(forKey: field)
      }
      if var vocabulary = library["metadata_vocabulary"] as? Object {
        for (name, value) in vocabulary {
          guard var field = value as? Object, let common = field.removeValue(forKey: "common") as? [Object] else { continue }
          if !common.isEmpty { field["common"] = common.map { [$0["name"] ?? NSNull(), $0["tracks"] ?? NSNull()] } }
          vocabulary[name] = field
        }
        library["common_columns"] = ["name", "tracks"]
        library["metadata_vocabulary"] = vocabulary
      }
      collection["library"] = library
    }
    if var memory = live["music_memory"] as? Object {
      collection["playback_guide"] = memory.removeValue(forKey: "playback_guide")
      live["music_memory"] = memory
    }

    let conversation = live.removeValue(forKey: "conversation") as? [[String:String]] ?? []
    let spoken = conversation.compactMap { $0["role"] == "listener" ? $0["text"] : nil }
    let requests = live.removeValue(forKey: "listener_messages_oldest_first") as? [String] ?? []
    // The separate request history can reach further back than the chat.
    let overlap = min(spoken.count, requests.count)
    if overlap > 0 && requests.suffix(overlap).elementsEqual(spoken.suffix(overlap)) {
      if requests.count > overlap {
        station["earlier_listener_messages_oldest_first"] = Array(requests.dropLast(overlap))
      }
    } else if !requests.isEmpty {
      station["listener_messages_oldest_first"] = requests
    }
    if !conversation.isEmpty { station["conversation"] = conversation }
    for field in ["notebook", "set_plan", "recent_plays", "playing", "up_next", "recording_notes",
                  "pairing_suggestions", "mix_points_enabled", "mix_intents", "saved_mix_preferences", "beatport_discovery"] {
      station[field] = live.removeValue(forKey: field)
    }
    packTracks(&station, fields: ["recent_plays"])
    if live["dj_budget"] != nil { packTracks(&station, fields: ["up_next"]) }
    packTracks(&live, fields: ["connected_tracks"])
    return try [collection, station, live].map { ["role":"user", "content":try Director.json($0)] }
  }

  // Send a column name once per table. Preserve IDs, row order, nested
  // profiles, numeric precision and missing values. Keep small results as-is.
  static func packTracks(_ object: inout Object, fields: [String]) {
    let preferred = ["id", "artist", "title", "genre", "bpm", "key", "release_year", "duration_seconds"]
    for field in fields {
      guard let rows = object[field] as? [Object], rows.count >= 4 else { continue }
      let keys = Set(rows.flatMap { $0.keys })
      let columns = preferred.filter(keys.contains) + keys.subtracting(preferred).sorted()
      let values: [[Any]] = rows.map { row in columns.map { row[$0] ?? NSNull() } }
      object[field] = ["columns": columns, "rows": values] as Object
    }
  }

  /// The default implicit breakpoint grows with the last tool result. Keep
  /// three earlier boundaries for later requests that start a new conversation.
  /// Never change the logical transcript or retain audio in a later request.
  static func prepare(_ body: inout Object, splitOpening: Bool) {
    guard let brief = body["instructions"] as? String, var input = body["input"] as? [Object] else { return }
    func marked(_ text: String) -> [Object] {
      [["type":"input_text", "text":text, "prompt_cache_breakpoint":["mode":"explicit"]]]
    }
    if splitOpening {
      for index in input.indices.prefix(2) {
        if let text = input[index]["content"] as? String { input[index]["content"] = marked(text) }
      }
    }
    input.insert(["role":"developer", "content":marked(brief)], at: 0)
    body["instructions"] = nil
    body["input"] = input
    body["prompt_cache_options"] = ["mode":"implicit"]
  }

  // Tool restrictions can change each round. Changing the schema itself
  // invalidates the prefix before the very first message.
  static func choice(_ tools: [Object], allowed: Set<String>?, exhausted: Bool, required: Bool) -> Object? {
    guard allowed != nil || exhausted else { return nil }
    let choices = tools.compactMap { tool -> [String:String]? in
      if tool["type"] as? String == "web_search" { return allowed == nil ? ["type":"web_search"] : nil }
      guard let name = tool["name"] as? String, allowed?.contains(name) ?? true,
            !exhausted || (name != "listen" && name != "rehearse_passage" && name != "audition_transition" && name != "find_loop_sources") else { return nil }
      return ["type":"function", "name":name]
    }
    return ["type":"allowed_tools", "mode":required ? "required" : "auto", "tools":choices]
  }
}
