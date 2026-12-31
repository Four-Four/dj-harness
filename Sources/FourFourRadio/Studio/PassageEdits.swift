import Foundation

extension PassageDraft {
  // A part number belongs to the immutable base score. Multiple parts can
  // play on the same deck, including multiple excerpts of the same song.
  private struct Edit: Decodable {
    let part: Int
    let start, end, lead_beat, loop_beats: Int?
    let cue_seconds, advance_ms, remove_move: Double?
    let move: Move?
    let echo_beats: Double?
    let feedback, decay_seconds: Float?
    let duck: Duck?
    let stem_moves: [StemMove]?
    let remove_duck, remove_answer: Bool?
    let answer: PhraseAnswer?
    let response: LocalResponse?
    let remove_response: Bool?
    let transpose: Int?
    let sample_key: String?
  }

  static var editsSchema: Object {
    let number = ["type":"number"], integer = ["type":"integer"]
    let move: Object = ["type":"object","additionalProperties":false,"required":["beat"],
      "properties":["beat":number,"gain":number,"low":number,"mid":number,"high":number,"filter":TransitionFX.sweep,
                    "echo":TransitionFX.unit,"reverb":TransitionFX.unit,
                    "feedback":TransitionFX.regen,"feedback_filter":TransitionFX.sweep] as Object]
    var fields: Object = ["part":integer,"start":integer,"end":integer,"lead_beat":integer,"loop_beats":integer,
      "cue_seconds":number,"advance_ms":number,"remove_move":number,"move":move]
    fields["response"] = LocalResponse.schema
    fields["remove_response"] = ["type":"boolean"]
    fields["answer"] = PhraseAnswer.schema
    fields["remove_answer"] = ["type":"boolean"]
    fields["transpose"] = ["type":"integer","minimum":-12,"maximum":12,"description":"Shift a sampler part by semitones while retaining hit lengths."] as Object
    fields["sample_key"] = ["type":"string","description":"Substitute a pad and keep the sampler part's timing, gain, EQ and effects."]
    fields["stem_moves"] = StemMove.schema
    fields["duck"] = Duck.schema(pair:false)
    fields["remove_duck"] = ["type":"boolean","description":"True to clear this part's sidechain instead of setting duck."]
    fields.merge(TransitionFX.settings) { old,_ in old }
    return ["type":"array","minItems":1,"items":["type":"object","additionalProperties":false,
      "required":["part"],"properties":fields] as Object]
  }

  static var liveSchema: Object {
    var schema = editsSchema
    var item = schema["items"] as? Object ?? [:]
    let fields = item["properties"] as? Object ?? [:]
    var live = fields.filter { ["part","end","lead_beat","move","remove_move","stem_moves"].contains($0.key) }
    if var move = live["move"] as? Object, var controls = move["properties"] as? Object {
      controls.removeValue(forKey:"feedback")
      controls.removeValue(forKey:"feedback_filter")
      move["properties"] = controls
      live["move"] = move
    }
    item["properties"] = live
    schema["items"] = item
    schema["maxItems"] = 64
    return schema
  }

  func edited(_ rows: [Object], substitutions: [String:RadioSampleBank.Cut] = [:]) throws -> Self {
    let fields: Set<String> = ["part","start","end","lead_beat","loop_beats","cue_seconds","advance_ms","remove_move","move","echo_beats","feedback","decay_seconds","duck","remove_duck","stem_moves","answer","remove_answer","transpose","sample_key","response","remove_response"]
    let controls: Set<String> = ["beat","gain","low","mid","high","filter","echo","reverb","feedback","feedback_filter"]
    guard !rows.isEmpty, rows.allSatisfy({ row in
      guard row.count > 1, fields.isSuperset(of:row.keys), !row.values.contains(where: { $0 is NSNull }) else { return false }
      if let raw = row["answer"] {
        guard let spec = raw as? Object, row["remove_answer"] as? Bool != true,
              Set(spec.keys).isSubset(of:["source","min_beats","fade_beats","threshold_db","floor","stem_set"]) else { return false }
      }
      if let raw = row["duck"] {
        guard let route = raw as? Object, row["remove_duck"] as? Bool != true,
              Set(route.keys).isSubset(of:["source","band","depth_db","threshold_db","attack_ms","hold_ms","release_ms"]),
              !route.values.contains(where:{ $0 is NSNull }) else { return false }
      }
      guard let raw = row["move"] else { return true }
      guard let move = raw as? Object, move.count > 1, controls.isSuperset(of:move.keys),
            !move.values.contains(where: { $0 is NSNull }) else { return false }
      return true
    }), let edits = try? JSONDecoder().decode([Edit].self, from:JSONSerialization.data(withJSONObject:rows))
    else { throw PlayerIssue("Supply part numbers with timing, controls, move or remove_move. Set duck or remove_duck, never both.") }
    var copy = self
    for edit in edits {
      guard (1...parts.count).contains(edit.part) else { throw PlayerIssue("Unknown part number in the base score.") }
      let i = edit.part - 1
      var p = copy.parts[i]
      if edit.remove_response == true { p.response = nil }
      else if let rule = edit.response { p.response = rule }
      if let v = edit.start { p.start = v }
      if let v = edit.end { p.end = v }
      if let v = edit.lead_beat { p.lead_beat = v }
      if let v = edit.loop_beats { p.loop_beats = v }
      if let v = edit.cue_seconds { p.cue_seconds = v }
      if let v = edit.advance_ms { p.advance_ms = v }
      if let v = edit.echo_beats { p.echo_beats = v }
      if let v = edit.feedback { p.feedback = v }
      if let v = edit.decay_seconds { p.decay_seconds = v }
      if let moves = edit.stem_moves {
        p.stem_moves = moves.isEmpty ? nil : moves
        if moves.isEmpty && p.stem == nil { p.stem_set = nil }
      }
      if edit.remove_answer == true { p.answer = nil }
      else if let answer = edit.answer { p.answer = answer }
      if let key = edit.sample_key {
        guard var pattern = p.sampler, let cut = substitutions[key] else {
          throw PlayerIssue("Use sample_key to replace a sampler sound in compose_passage.")
        }
        pattern.key = key
        p.sampler = pattern
        p.id = cut.id
        p.cue_seconds = cut.start_seconds
        p.stem = cut.stem
        p.stem_set = cut.stem_set
      }
      if let shift = edit.transpose {
        guard var pattern = p.sampler, (-12...12).contains(shift) else { throw PlayerIssue("Transpose a sampler part by up to 12 semitones.") }
        pattern.hits = try pattern.steps.map { old in
          var h = old
          let pitch = pattern.pitch(h)
          guard (-12...12).contains(pitch), (-12...12).contains(pitch+shift) else { throw PlayerIssue("Transposed hit exceeds one octave.") }
          h.pitch = pitch+shift
          h.note = nil
          if h.duration_beats == nil { h.keep_duration = true }
          return h
        }
        p.sampler = pattern
      }
      if edit.remove_duck == true { p.duck = nil }
      else if let key = edit.duck { p.duck = key }
      if let beat = edit.remove_move {
        guard let index = p.moves?.firstIndex(where: { $0.beat == beat }) else {
          throw PlayerIssue("No move at that beat in part \(edit.part).")
        }
        p.moves?.remove(at:index)
      }
      if let m = edit.move {
        var moves = p.moves ?? []
        if let j = moves.firstIndex(where: { $0.beat == m.beat }) {
          let old = moves[j]
          moves[j] = Move(beat:m.beat,gain:m.gain ?? old.gain,low:m.low ?? old.low,
            mid:m.mid ?? old.mid,high:m.high ?? old.high,filter:m.filter ?? old.filter,
            echo:m.echo ?? old.echo,reverb:m.reverb ?? old.reverb,
            feedback:m.feedback ?? old.feedback,feedback_filter:m.feedback_filter ?? old.feedback_filter)
        } else {
          moves.insert(m,at:moves.firstIndex(where: { $0.beat > m.beat }) ?? moves.count)
        }
        p.moves = moves
      }
      copy.parts[i] = p
    }
    // Validate the whole edit together. Adjacent boundaries can move in one request.
    try copy.validate()
    return copy
  }
}

extension DeckPassage {
  func report(basedOn base: DeckPassage?, full: Bool) throws -> Object {
    if full {
      var result = metadata
      result["draft"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(draft))
      result["chat_cues"] = chatCues.map { ["beat":$0.beat,"text":$0.text] as Object }
      return result
    }
    guard let base else { return metadata }
    var result: Object = ["passage":name,"based_on":base.name,"part_count":clips.count,
                          "next_start":continuation.info()]
    // Re-resolving the anchor can change other decks too. A replacement
    // deck can renumber the parts that follow. Return all affected slots.
    result["changed_parts"] = clips.enumerated().compactMap { i, clip -> Object? in
      if base.clips.indices.contains(i) {
        let old = base.clips[i]
        if old.part == clip.part && old.cue == clip.cue && old.offset == clip.offset && old.rate == clip.rate { return nil }
      }
      var info = clip.info
      info["part"] = i+1
      return info
    }
    if !rhythmChecks.isEmpty || !base.rhythmChecks.isEmpty { result["rhythm_checks"] = rhythmChecks.map(\.info) }
    if bpm != base.bpm { result["bpm"] = bpm }
    if bpm != base.bpm || draft.length != base.draft.length {
      result["beats"] = draft.length
      result["seconds"] = Double(draft.length)*beat
    }
    if order != base.order { result["lead_order"] = order }
    if !base.chatCues.isEmpty || !chatCues.isEmpty { result["chat_beats"] = chatCues.map(\.beat) }
    return result
  }
}
