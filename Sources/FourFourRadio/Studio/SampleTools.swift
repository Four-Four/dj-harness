import Foundation

extension SamplePattern {
  static let toolHelp = """
    sample_bank with {} lists cuts and recent_master (up to 128 beats). master_beat is absolute on that rolling clock. For the last four beats use end_beat minus four and beats:4. Stay on one side of a seek. Omit channels for the limited master. channels:[2,5] captures those decks before limiting, [6] isolates shared FX. Use channel_ranges before they expire. Master cuts expire on eviction, new chat or quit unless saved via repertoire. Library cuts last in this chat.
    For a library cut supply start_seconds and either seconds (exact cue) or beats (snapped if gridded). Add slice_beats for up to 16 pads. beats:4 and slice_beats:0.5 yields eight half beats. Silent slices retain their positions. Use slice_set with groovebox. Inspect attacks via groove_key with optional band, min_velocity, summary_only and source bpm for a cut in seconds.
    Test {"check_key":"PAD","bpm":122,"repeat_beats":4,"hit":{"beat":0,"pitch":2,"keep_duration":true}} for a gap or truncated tail. For patterns use solo_lanes or mute_lanes by name without changing the pad.
    Play via compose_passage with {"deck":5,"start":4,"end":20,"sampler":{"key":"PAD","repeat_beats":4,"hits":[{"beat":0},{"beat":2.75,"velocity":0.6,"gate":0.25,"pitch":-3,"reverse":true}]}}. Hit beats start at the part. Moves use passage beats. Omit hits to trigger at zero. Omit repeat_beats for one shot, except pattern keys loop automatically. Retriggers choke only that part. from_cycle is inclusive, until_cycle exclusive, both zero-based.
    Pitch changes speed unless keep_duration or duration_beats fits the cut (0.5–2× length). Gate still truncates. Give a cut root C4 to use note Eb4 within an octave. Stack parts for chords. Start near ±2 semitones and 4% duration change for exposed singing. Use preserve_formants only for a solo voice. For artifacts try a shorter accent, cleaner source or native pitch.
    """
  static var hitSchema: Object {
    ["type":"object","additionalProperties":false,"required":["beat"],
      "properties":["beat":["type":"number","minimum":0] as Object,
                    "note":["type":"string","description":"Note with octave relative to root, in place of pitch."],
                    "from_cycle":["type":"integer","minimum":0] as Object,"until_cycle":["type":"integer","minimum":1] as Object,
                    "pitch":["type":"integer","minimum":-12,"maximum":12,"description":"Semitones"] as Object,
                    "gate":["type":"number","minimum":0.015625,"maximum":64,"description":"Length in beats"] as Object,
                    "keep_duration":["type":"boolean"],"preserve_formants":["type":"boolean"],
                    "duration_beats":["type":"number","minimum":0.015625,"maximum":64] as Object,
                    "reverse":["type":"boolean"],"velocity":TransitionFX.unit] as Object]
  }
  static var schema: Object {
    let hit = hitSchema
    return ["type":"object","additionalProperties":false,"required":["key"],
      "description":"Use in place of id and cue_seconds for a layer. No lead, loop, sync, stem or advance fields.",
      "properties":["key":["type":"string"],"root":["type":"string","description":"Pitch of the cut, e.g. F#3."],
        "hits":["type":"array","minItems":1,"maxItems":64,"items":hit,"description":"Increasing beats in the pattern."] as Object,
        "repeat_beats":["type":"number","minimum":0.25,"maximum":64] as Object,
        "swing":["type":"number","minimum":0,"maximum":1,"description":"Delay offbeat sixteenths up to triplet swing."] as Object] as Object]
  }
}

extension Director {
  func sampleTool(audio: Bool) -> Object {
    var fields: Object = [
      "id":["type":"string"], "name":["type":"string","maxLength":40] as Object,
      "stem":["type":"string","enum":StemSet.parts] as Object,"stem_set":["type":"string"],
      "start_seconds":["type":"number","minimum":0] as Object,
      "seconds":["type":"number","minimum":0.02,"maximum":audio ? 12 : 8] as Object,
      "master_beat":["type":"number","minimum":0] as Object,
      "channels":["type":"array","items":["type":"integer","minimum":1,"maximum":6] as Object,"minItems":1,"maxItems":6,
        "description":"With master_beat only. Select decks 1–5 and/or shared FX return 6 in recent_master.channel_ranges before the master limiter. Omit for the limited master."] as Object,
      "beats":["type":"number","minimum":0,"maximum":40] as Object,
      "slice_beats":["type":"number","minimum":0.25,"maximum":32,"description":"Equal parts in quarter-beat steps, up to 16 pads, 8s each and 16s total."] as Object,
      "repeat_beats":["type":"number","minimum":0.25,"maximum":64,"description":"With bpm, test a repeating hit. The check reports gaps and truncation. Audio previews center on the first repeat (up to 2s). Omit start_seconds and seconds."] as Object,
      "check_key":["type":"string","description":"Inspect locally without sending audio. Optional hit at beat 0 and bpm."],
      "hit":SamplePattern.hitSchema, "root":["type":"string"],
      "solo_lanes":LaneMonitor.schema,"mute_lanes":LaneMonitor.schema,
      "groove_key":["type":"string","description":"Measure hits and accents locally. Include source bpm for a cut in seconds."],
      "band":GrooveBand.schema,"min_velocity":TransitionFX.unit,
      "summary_only":["type":"boolean","description":"With groove_key, omit the hit list."],
      "bpm":["type":"number","minimum":40,"maximum":300] as Object,
      "offset":["type":"integer","minimum":0] as Object]
    if audio { fields["hear_key"] = ["type":"string","description":"Preview up to 12s. Optional hit at beat 0, bpm and root. start_seconds and seconds select the rendered excerpt. Cost rounds up."] }
    return tool("sample_bank","List pads or cut 0.02–8s. Use name, id, start_seconds and seconds (exact) or beats (grid) with optional stem, stem_set or slice_beats. For recent output use name, master_beat and beats, optionally channels within channel_ranges. groove_key extracts accents. check_key tests pitch, timing and repeat_beats locally." + (audio ? " hear_key sends the preview." : ""),fields,[])
  }
}

extension PassageStudio {
  private struct Request: Decodable {
    var name, id, stem, stem_set, hear_key, check_key, root: String?
    var hit: SamplePattern.Hit?
    var start_seconds, seconds, bpm, master_beat, beats, slice_beats, repeat_beats: Double?
    var channels: [Int]?
    var groove_key: String?
    var band: GrooveBand?
    var min_velocity: Float?
    var summary_only: Bool?
    var offset: Int?
  }

  func pad(_ key: String, library: Catalog, active: [String:Song]) async throws -> RadioSample {
    // Cue limits can change while a pad remains in memory.
    let stored = pads[key]?.cut ?? bank.saved.first(where:{ $0.key == key })
    if let saved = stored {
      if let pattern = saved.loop {
        try pattern.checkSources(instrumentSources(saved,library:library,active:active),requireAll:true)
      } else if !saved.isInstrument, saved.masterIDs == nil,
                let song = active[saved.id] ?? library.byID[saved.id],
                !song.mixIntent.permitsSample(from:saved.start_seconds,to:saved.start_seconds+saved.seconds) {
        throw PlayerIssue("The pad now conflicts with protected music or cue limits.")
      }
    }
    if let cut = pads[key] { return cut }
    if let cut = bank.masterCuts.first(where:{ $0.cut.key == key }) {
      pads[key] = cut
      return cut
    }
    guard let cut = stored else {
      throw PlayerIssue("Unknown key. Check sample_bank.")
    }
    if cut.isInstrument {
      let songs = instrumentSources(cut,library:library,active:active)
      let sample = try await Self.prepare { try RadioSample.instrument(cut,songs:songs) }
      pads[key] = sample
      return sample
    }
    guard let song = active[cut.id] ?? library.byID[cut.id] else {
      throw PlayerIssue("Unknown key or missing recording. Check sample_bank.")
    }
    let sample = try await Self.prepare {
      try RadioSample.read(song,name:cut.name,stem:cut.stem,start:cut.start_seconds,seconds:cut.seconds,saved:cut)
    }
    pads[key] = sample
    return sample
  }

  func samples(_ args: Object, library: Catalog, active: [String:Song], allowance: Int,
               known: (String)->Bool) async throws -> (String,AudioComparison.Passage?) {
    let fields = Set(args.keys).subtracting(["clip_reports"])
    let saved = Array(bank.saved.reversed())
    guard let request = try? JSONDecoder().decode(Request.self,from:JSONSerialization.data(withJSONObject:args)) else {
      throw PlayerIssue("Check sample name, key, recording ID and numeric crop times.")
    }
    if fields.isSubset(of:["offset"]) {
      let start = request.offset ?? 0
      guard (0...saved.count).contains(start) else { throw PlayerIssue("Invalid sample bank offset.") }
      let page = saved.dropFirst(start).prefix(16)
      var info: Object = ["samples":page.map(\.info),"count":saved.count]
      info["recent_master"] = bank.recent.info
      info["master_cuts"] = bank.masterCuts.map { $0.cut.info }
      info["phrases"] = bank.phrases.map { ["name":$0.name,"beats":$0.draft.length,"parts":$0.draft.parts.count] as Object }
      if start+page.count < saved.count { info["next_offset"] = start+page.count }
      return (try Director.json(info),nil)
    }
    if fields.subtracting(["channels"]) == ["master_beat","beats","name"], let start = request.master_beat,
       let beats = request.beats, let name = request.name {
      let recent = bank.recent
      let sample = try await Self.prepare { try recent.capture(name,at:start,beats:beats,channels:request.channels) }
      try Task.checkCancellation()
      bank.storeMaster(sample)
      pads[sample.cut.key] = sample
      return (try Director.json(sample.cut.info),nil)
    }
    if fields.isSubset(of:["groove_key","bpm","band","min_velocity","summary_only"]), let key = request.groove_key {
      let cut = try await pad(key,library:library,active:active)
      let groove = try await Self.prepare {
        try cut.measureGroove(bpm:request.bpm,band:request.band ?? .full)
      }
      let hits = try groove.selected(minimum:request.min_velocity ?? 0)
      var report: Object = ["groove_key":key,"span_beats":groove.span,"band":groove.band.rawValue,
        "detected":groove.detected,"hit_count":hits.count,"method":"Estimated attacks and relative accents. Up to 64 strongest."]
      if request.summary_only != true { report["hits"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(hits)) }
      return (try Director.json(report),nil)
    }
    if let key = request.hear_key ?? request.check_key {
      let listen = request.hear_key != nil
      var allowed: Set<String> = [listen ? "hear_key" : "check_key","hit","root","bpm","repeat_beats","solo_lanes","mute_lanes"]
      if listen && request.repeat_beats == nil { allowed.formUnion(["start_seconds","seconds"]) }
      guard fields.isSubset(of:allowed), request.root == nil || request.hit != nil,
            (request.hit == nil && request.repeat_beats == nil) || request.bpm != nil,
            (40...300).contains(request.bpm ?? 120) else {
        throw PlayerIssue("Use check_key or hear_key. Include bpm for a hit or repeat. Omit crop times with repeat_beats.")
      }
      if let raw = args["hit"] {
        guard let values = raw as? Object, let schema = SamplePattern.hitSchema["properties"] as? Object,
              Set(values.keys).isSubset(of:schema.keys), !values.values.contains(where:{ $0 is NSNull }) else {
          throw PlayerIssue("Use a single valid sampler hit without extra fields.")
        }
      }
      if listen && allowance <= 0 { throw PlayerIssue("Audio is unavailable. Local sampling still works.") }
      let cut = try await pad(key,library:library,active:active)
      let songs = instrumentSources(cut.cut,library:library,active:active)
      let monitor = try LaneMonitor.read(args,loop:cut.cut.loop)
      return try await Self.prepare {
        var source = cut
        if let loop = cut.cut.loop, monitor != nil || (request.bpm ?? loop.bpm) != loop.bpm {
          source = try RadioSample.instrument(cut.cut,songs:songs,bpm:request.bpm,monitor:monitor)
        }
        var info: Object = ["sample":source.cut.info]
        if let loop = source.cut.loop {
          let checks = loop.concerns.filter { monitor?.names.contains($0["lane"] as? String ?? "") != false }
          if !checks.isEmpty { info["tuning_checks"] = checks }
        }
        info["monitored_lanes"] = monitor?.names.sorted()
        info["extra_trim_db"] = source.monitorTrimDB.map(RegionMap.rounded)
        var label: String?
        if let bpm = request.bpm, request.hit != nil || request.repeat_beats != nil {
          let (rendered,check) = try source.audition(request.hit ?? .init(beat:0),root:request.root,
                                                     bpm:bpm,repeatBeats:request.repeat_beats)
          source = rendered
          info["hit"] = check.info
          label = "\(check.pitch) st · \(check.mode) · \(bpm) bpm"
          if let beats = request.repeat_beats {
            var timing = check.repeatTiming(beats,bpm:bpm)
            let midpoint = RegionMap.rounded(source.duration/2)
            timing["repeat_at_s"] = midpoint
            info["repeat"] = timing
            label = (label ?? "") + " · \(beats) beats · retrigger at \(midpoint)s"
          }
        }
        info["levels"] = source.levelReport
        guard listen else { return (try Director.json(info),nil) }
        if let monitor {
          label = [label,"Lanes " + monitor.names.sorted().joined(separator:", ")].compactMap { $0 }.joined(separator:" · ")
        }
        let audio = try source.preview(allowance:allowance,offset:request.start_seconds ?? 0,length:request.seconds,
                                       processing:label,monitor:monitor)
        info["clip"] = "next reply"
        info["seconds_left"] = allowance-audio.seconds
        return (try Director.json(info),audio)
      }
    }
    guard fields.isSubset(of:["name","id","stem","stem_set","start_seconds","seconds","beats","slice_beats"]),
          let id = request.id, let name = request.name, let start = request.start_seconds,
          known(id) || sources.contains(id) || saved.contains(where: { $0.id == id }),
          let song = active[id] ?? library.byID[id] else {
      throw PlayerIssue("Supply a known recording id, name, start_seconds and seconds or beats. Omit all arguments to list pads.")
    }
    if let beats = request.beats, !fields.contains("seconds") {
      return (try await beatCuts(song,name:name,start:start,beats:beats,slice:request.slice_beats,
                                 stem:request.stem,set:request.stem_set),nil)
    }
    guard let seconds = request.seconds, !fields.contains("beats"), !fields.contains("slice_beats") else {
      throw PlayerIssue("Use seconds alone or beats with optional slice_beats.")
    }
    guard song.mixIntent.permitsSample(from:start,to:start+seconds) else {
      throw PlayerIssue("That section conflicts with protected music or cue limits. Choose another crop.")
    }
    let (source,isolation) = try await Self.prepare {
      let sample = try RadioSample.read(song,name:name,stem:request.stem,start:start,seconds:seconds,stemSet:request.stem_set)
      let original = request.stem == nil ? nil : try? RadioSample.read(song,name:name,stem:nil,start:start,seconds:seconds)
      return (sample, original.map { sample.isolationReport(against:$0) })
    }
    var cut = source
    try Task.checkCancellation()
    cut.cut = bank.store(cut.cut)
    pads[cut.cut.key] = cut
    var result = cut.cut.info
    result["peak"] = cut.peak
    result["levels"] = cut.levelReport
    result["isolation"] = isolation
    if let bpm = song.bpm { result["source_bpm"] = bpm }
    result["source_key"] = song.key.nonempty
    return (try Director.json(result),nil)
  }

  // Resolve sample references before decoding ordinary parts. Never accept
  // model-provided substitute file metadata for a saved sample.
  func sampleRows(_ input: [Object], library: Catalog, active: [String:Song]) async throws -> [Object] {
    var rows = input
    for i in rows.indices where rows[i]["sampler"] != nil {
      guard let raw = rows[i]["sampler"] as? Object, let key = raw["key"] as? String,
            Set(raw.keys).isSubset(of:["key","hits","repeat_beats","swing","root"]),
            raw["hits"] == nil || (raw["hits"] as? [Object])?.allSatisfy({
              Set($0.keys).isSubset(of:["beat","gate","velocity","pitch","reverse","note","from_cycle","until_cycle","duration_beats","keep_duration","preserve_formants"])
            }) == true else { throw PlayerIssue("Use a saved sampler key and valid hit controls.") }
      let cut = try await pad(key,library:library,active:active).cut
      guard (rows[i]["id"] == nil || rows[i]["id"] as? String == cut.id),
            (rows[i]["stem"] == nil || rows[i]["stem"] as? String == cut.stem),
            (rows[i]["stem_set"] == nil || rows[i]["stem_set"] as? String == cut.stem_set),
            (rows[i]["cue_seconds"] == nil || rows[i]["cue_seconds"] as? Double == cut.start_seconds) else {
        throw PlayerIssue("Omit id, stem, stem_set and cue_seconds on the sampler. To retrim, capture a new cut.")
      }
      if let loop = cut.loop, raw["hits"] == nil, raw["repeat_beats"] == nil,
         let start = rows[i]["start"] as? Int, let end = rows[i]["end"] as? Int,
         (0...768).contains(start), end >= start+loop.beats {
        var repeating = raw
        repeating["repeat_beats"] = loop.beats
        rows[i]["sampler"] = repeating
      }
      rows[i]["id"] = cut.id
      rows[i]["cue_seconds"] = cut.start_seconds
      rows[i]["stem"] = cut.stem
      rows[i]["stem_set"] = cut.stem_set
    }
    return rows
  }
}
