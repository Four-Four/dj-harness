import Foundation

extension SamplePattern {
  static let brief = """
    Channel 5 is always available for samples alongside decks 1–4. Layer up to four independent cuts or pitches at once by adding multiple sampler parts on 5, each with its own gain, EQ, effects and timing. A sound from an earlier record can return later, or preview a future hook. Use your judgement. sample_bank with no arguments lists cuts and recent_master, up to 128 beats of presented output. Capture an accidental blend by giving name, master_beat (absolute on that rolling clock, not a passage beat) and beats, e.g. start 4 beats before end_beat for a 4-beat cut. Use 0.02–8 seconds. The last 8 master cuts and phrases using them expire at eviction, new chat or quit unless saved through repertoire. For a library cut, give it a name, recording id, start_seconds, seconds and optional cached stem to capture a precise new cut. Use current, queued, recent or discovered IDs. Capture is local. To transfer timing and accents, call sample_bank with groove_key and the original bpm on a precisely cropped percussion cut. It returns estimated hits to use or adapt on another sound. No quantization. Library cuts persist in this chat across turns. Trim by making a new cut. Keep the returned key.
    In compose_passage add a layer like {"deck":5,"start":4,"end":20,"sampler":{"key":"RETURNED_KEY","repeat_beats":4,"hits":[{"beat":0},{"beat":2.75,"velocity":0.6,"gate":0.25,"pitch":-3,"reverse":true}]}}. Omit id and cue_seconds on this layer. Hit beats are relative to part start, moves stay on the passage clock. For a single cut omit hits to trigger at zero and omit repeat_beats to play once. A groovebox pattern key by itself repeats automatically. Retriggers choke only the same part. By default pitch changes speed. Per hit, keep_duration:true holds the original length, or duration_beats fits the complete cut to a beat count (0.5–2× original length). Gate still truncates. For a solo vocal, preserve_formants:true uses pitch-synchronous grains and defaults to the original length. It can misread chords or noisy sources. For melodic hits give the cut a root (e.g. C4), then set each note within an octave (e.g. Eb4). Stack parts for chords. To morph a rhythm, trade individual hits between parts via zero-based from_cycle (inclusive) and until_cycle (exclusive). Use channel gain, EQ and effects as usual. To change the pattern replace that deck via based_on. When audio is available, sample_bank with hear_key previews just the cut. rehearse_passage lets you judge it in context. Schedule like any passage. Avoid claiming a cut played until playback confirms it.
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
      "stem":["type":"string","enum":["vocals","drums","instruments","bass"]] as Object,
      "start_seconds":["type":"number","minimum":0] as Object,
      "seconds":["type":"number","minimum":0.02,"maximum":audio ? 12 : 8] as Object,
      "master_beat":["type":"number","minimum":0] as Object,
      "beats":["type":"number","minimum":0,"maximum":40] as Object,
      "groove_key":["type":"string","description":"Extract hits from this cut. Include source bpm."],
      "bpm":["type":"number","minimum":40,"maximum":300] as Object,
      "offset":["type":"integer","minimum":0] as Object]
    if audio { fields["hear_key"] = ["type":"string","description":"Preview up to 12s. Optional start_seconds relative to this pad and seconds. Cost rounds up."] }
    return tool("sample_bank","List samples, recent_master and saved phrases. For a local library cut use id, name, start_seconds, seconds and optional stem. For master use name, master_beat and beats. Cut length 0.02–8 seconds. No beat snapping.",fields,[])
  }
}

extension PassageStudio {
  private struct Request: Decodable {
    var name, id, stem, hear_key: String?
    var start_seconds, seconds, bpm, master_beat, beats: Double?
    var groove_key: String?
    var offset: Int?
  }

  func pad(_ key: String, library: Catalog, active: [String:Song]) async throws -> RadioSample {
    if let cut = pads[key] { return cut }
    if let cut = bank.masterCuts.first(where:{ $0.cut.key == key }) {
      pads[key] = cut
      return cut
    }
    guard let cut = bank.saved.first(where: { $0.key == key }) else {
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
    if fields == ["master_beat","beats","name"], let start = request.master_beat,
       let beats = request.beats, let name = request.name {
      let recent = bank.recent
      let sample = try await Self.prepare { try recent.capture(name,at:start,beats:beats) }
      try Task.checkCancellation()
      bank.storeMaster(sample)
      pads[sample.cut.key] = sample
      return (try Director.json(sample.cut.info),nil)
    }
    if fields == ["groove_key","bpm"], let key = request.groove_key, let bpm = request.bpm {
      let cut = try await pad(key,library:library,active:active)
      let hits = try await Self.prepare { try cut.groove(bpm:bpm) }
      let data = try JSONSerialization.jsonObject(with:JSONEncoder().encode(hits))
      return (try Director.json(["groove_key":key,"span_beats":cut.cut.seconds*bpm/60,"hits":data,
        "method":"Estimated attacks and relative accents from the exact crop. Up to 64."] as Object),nil)
    }
    if fields.isSubset(of:["hear_key","start_seconds","seconds"]), let key = request.hear_key {
      guard allowance > 0 else { throw PlayerIssue("Audio is unavailable. Local sampling still works.") }
      let cut = try await pad(key,library:library,active:active)
      if let loop = cut.cut.loop {
        try loop.checkSources(instrumentSources(cut.cut,library:library,active:active),requireAll:true)
      }
      let audio = try await Self.prepare {
        try cut.preview(allowance:allowance,offset:request.start_seconds ?? 0,length:request.seconds)
      }
      return (try Director.json(["sample":cut.cut.info,"seconds_left":allowance-audio.seconds,"clip":"next reply"] as Object),audio)
    }
    guard fields.isSubset(of:["name","id","stem","start_seconds","seconds"]),
          let id = request.id, let name = request.name, let start = request.start_seconds, let seconds = request.seconds,
          known(id) || sources.contains(id) || saved.contains(where: { $0.id == id }),
          let song = active[id] ?? library.byID[id] else {
      throw PlayerIssue("List with no arguments or supply a known recording id, name, start_seconds, seconds and optional stem.")
    }
    if song.mixIntent.protected.contains(where: { $0.overlaps(start..<(start+max(0,seconds))) }) {
      throw PlayerIssue("That section is protected. Choose another crop.")
    }
    var cut = try await Self.prepare {
      try RadioSample.read(song,name:name,stem:request.stem,start:start,seconds:seconds)
    }
    try Task.checkCancellation()
    cut.cut = bank.store(cut.cut)
    pads[cut.cut.key] = cut
    var result = cut.cut.info
    result["peak"] = cut.peak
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
            (rows[i]["cue_seconds"] == nil || rows[i]["cue_seconds"] as? Double == cut.start_seconds) else {
        throw PlayerIssue("Omit id, stem and cue_seconds on the sampler. To retrim, capture a new cut.")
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
    }
    return rows
  }
}
