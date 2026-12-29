import Foundation

enum Groovebox {
  static let brief = """
    The pattern key can be at pitch zero while individual lanes are heavily transposed. Check tuning_checks on the actual hits. To keep a rhythm while changing a hook, use based_on and replace just its lane or remove that lane by name.
    To trade hits gradually, use groovebox with based_on and morph_to (two equal-length pattern keys), cycles:8 and an optional name or bpm. Match lane names for replacements. Offbeat hits change before strong beats. You can use grids, hits or borrowed grooves. Up to 12 lanes total, 3–32 cycles, 64 beats, 40 seconds. The resulting single pad runs the entire change. Rehearse any section before scheduling.
    To borrow timing and accents, try a groovebox lane like {"name":"answer","sound":"rim","groove":{"key":"PAD","band":"high","gate":0.125}}. The Mac measures the pad locally once and plays only sound. Band full, low or high estimates attacks, not instruments. Use source bpm inside groove for a cut in seconds. Beat cuts know their length. Use min_velocity to drop weak hits. Borrowed hits keep their timing even with pattern swing. To try another sound, send based_on plus only the lane name and sound. Save rhythm alone via repertoire with action save, name, key, groove_only:true. Reuse via groove:{"item":"ITEM"}.
    To rearrange a sample_bank batch on ONE lane, use its slice_set as sound. Example {"name":"Reply","beats":4,"lanes":[{"name":"chops","sound":"SLICE_SET","order":[1,2,0,-4,1,1,7,8],"step_beats":0.5}]}. Numbers select the original slices, 0 rests, negatives reverse. Use 0 for skipped slices. The order repeats. It fits each step at the lead tempo without changing pitch (50–200% of source duration). For faster cuts or a native-speed stutter use fit:false. Audition with check_key or hear_key at the intended bpm.
    Never put toy-keyboard beeps, pitched blips, electronic doorbells or bouncy preset melodies on the sampler. This includes custom patches, PCM, transposed drums, library cuts and saved patterns. For a melodic answer, cut a real instrument or phrase from a record. For hand percussion, look for a suitable drum stem. Keep synthetic drums percussive. If a sound is borderline, hear it in the mix when possible, swap it or leave it out.
    groovebox is your offline drum machine and sequencer. Design percussion with patch. Combine voices, library/stem cuts and patches in lanes. Example {"name":"Air","beats":4,"lanes":[{"name":"metal","sound":"hat","grid":"..X...x...X...3."}]}. A pattern key alone in sampler on deck 5 loops at the lead tempo with independent hit pitch. Each pattern takes one pad. Use additional pads for separate EQ or sends. Sidechain sees channel 5 as a whole. Inspect or vary with based_on. You can prepare these at any time, preview with sample_bank hear_key when audio is available, rehearse in context and save via repertoire. Nothing plays until scheduled. Use your judgement.
    """
  static var fields: Object {
    let text: Object = ["type":"string"]
    func number(_ a: Double, _ b: Double) -> Object { ["type":"number","minimum":a,"maximum":b] }
    let unit = TransitionFX.unit
    let synth: Object = [
      "voice":["type":"string","enum":DrumPatch.percussion.map(\.rawValue)] as Object,
      "hz":number(20,4000),"start_hz":number(20,8000),"sweep_ms":number(1,1000),
      "attack_ms":number(0,500),"decay_ms":number(20,3000),"noise":unit,
      "cutoff_hz":number(60,20000),"drive":unit,
      "wave":["type":"array","minItems":4,"maxItems":128,"items":number(-1,1),
              "description":"One original waveform cycle for a textured percussion hit. Avoid simple periodic tones."] as Object,
      "pcm16":["type":"string","maxLength":21848,"description":"Alternatively supply only base64 signed 16-bit LE mono PCM and sample_rate. Original one-shot, 20 ms to 8192 samples."] as Object,
      "sample_rate":["type":"integer","minimum":8000,"maximum":48000] as Object]
    let lane: Object = [
      "name":text,"sound":["type":"string","description":"A voice, patch key, library cut key or slice_set."] as Object,
      "groove":GrooveTransfer.schema,
      "order":["type":"array","minItems":1,"maxItems":64,
        "items":["type":"integer","minimum":-16,"maximum":16] as Object,
        "description":"For slice_set only. Source numbers in order, 0 rest, negative reverse. Repeats to fill beats. Omit grid, hits, repeat_beats and root."] as Object,
      "fit":["type":"boolean","description":"With order, fit slices to the step without changing pitch (default true). False plays at native speed and gates at the next step."],
      "grid":["type":"string","description":"x hit, X accent, 1–9 velocity, . rest. Repeats to fill beats. Spaces and | ignored."] as Object,
      "step_beats":["type":"number","minimum":1.0/64,"maximum":16,"description":"Grid 1/64–4 beats. For order, 1/8–16 beats, defaults to slice_beats."] as Object,"repeat_beats":number(0.25,16),
      "hits":["type":"array","items":SamplePattern.hitSchema,"minItems":1,"maxItems":64] as Object,
      "root":text,"gain":unit,"pan":number(-1,1),"choke":["type":"string","description":"Hits cut off earlier hits in this group."]]
    return [
      "name":["type":"string","maxLength":40] as Object,
      "morph_to":text,"cycles":["type":"integer","minimum":3,"maximum":32] as Object,
      "based_on":text,"beats":["type":"integer","minimum":1,"maximum":16] as Object,
      "bpm":number(40,300),"swing":unit,
      "remove":["type":"array","items":text,"maxItems":12] as Object,
      "patch":["type":"object","properties":synth,"additionalProperties":false] as Object,
      "lanes":["type":"array","maxItems":12,"items":["type":"object","properties":lane,
        "required":["name","sound"],"additionalProperties":false] as Object] as Object]
  }

  static func validateKeys(_ args: Object) throws {
    func check(_ object: Object, _ schema: Object) throws {
      if let key = object.keys.first(where: { schema[$0] == nil }) {
        throw PlayerIssue("Unknown groovebox field \(key.prefix(60)).")
      }
    }
    let schema = fields
    try check(args,schema)
    if let patch = args["patch"] as? Object, let spec = schema["patch"] as? Object,
       let props = spec["properties"] as? Object { try check(patch,props) }
    if let lanes = args["lanes"] as? [Object], let spec = schema["lanes"] as? Object,
       let item = spec["items"] as? Object, let props = item["properties"] as? Object,
       let hit = SamplePattern.hitSchema["properties"] as? Object {
      for lane in lanes {
        try check(lane,props)
        for h in lane["hits"] as? [Object] ?? [] { try check(h,hit) }
      }
    }
  }

  struct Request: Decodable {
    var name, based_on, morph_to: String?
    var cycles: Int?
    var beats: Int?
    var bpm, swing: Double?
    var lanes: [DrumLoop.Lane]?
    var remove: [String]?
    var patch: DrumPatch?
  }
}

extension Director {
  func grooveboxTool() -> Object {
    tool("groovebox","List instruments with {}. No toy keyboard sounds, beeps or pitched drum melodies. Give name and either patch or lanes. Use grid, timed hits, slice order or groove per lane. Defaults 4 beats, preview 120 bpm, lane gain 0.7. based_on alone reads a key. To make a new version send based_on with changed patch fields or replacement lanes by name, optional remove names. A lane with only name and sound substitutes the sound and keeps its settings. Returns a reusable sampler key. No playback.",Groovebox.fields,[])
  }
}

extension PassageStudio {
  func groovebox(_ arguments: Object, library: Catalog, active: [String:Song]) async throws -> String {
    var args = arguments
    args["clip_reports"] = nil
    let saved = bank.saved
    if args.isEmpty {
      let items = saved.reversed().filter(\.isInstrument).map { ["key":$0.key,"name":$0.name,"kind":$0.loop == nil ? "patch" : "pattern"] }
      return try Director.json(["instruments":items,"voices":DrumPatch.percussion.map(\.rawValue)] as Object)
    }
    try Groovebox.validateKeys(args)
    guard !args.values.contains(where:{ $0 is NSNull }) else {
      throw PlayerIssue("Omit unused groovebox fields.")
    }
    guard let request = try? JSONDecoder().decode(Groovebox.Request.self,from:JSONSerialization.data(withJSONObject:args)) else {
      throw PlayerIssue("Check patch, lane names, sound keys, grids or timed hits.")
    }
    func lookup(_ key: String) -> RadioSampleBank.Cut? {
      pads[key]?.cut ?? saved.first { $0.key == key }
    }
    let base = request.based_on.flatMap(lookup)
    if request.cycles != nil && request.morph_to == nil { throw PlayerIssue("Use cycles with morph_to.") }
    if request.based_on != nil {
      guard let base, base.isInstrument else { throw PlayerIssue("Use a patch or pattern key from groovebox.") }
      if args.count == 1 {
        var info = base.info
        if let loop = base.loop {
          info["swing"] = loop.swing
          let editable = loop.lanes.map { lane in
            var row = lane
            row.borrowed = nil
            return row
          }
          info["lanes"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(editable))
          info["sounds"] = loop.sources.map(\.info)
        } else if let patch = base.patch {
          if let data = patch.pcm16 { info["pcm_bytes"] = Data(base64Encoded:data)?.count; info["sample_rate"] = patch.sample_rate }
          else { info["patch"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(patch)) }
        }
        return try Director.json(info)
      }
    }
    let label = (request.name ?? base?.name ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
    guard (1...40).contains(label.count), !label.contains(where:{ $0.isNewline }) else {
      throw PlayerIssue("Name this patch or pattern in 1–40 characters.")
    }
    let key = "g-" + String(UUID().uuidString.prefix(12))
    let sample: RadioSample
    if var patch = request.patch {
      guard base?.loop == nil, Set(args.keys).isSubset(of:["patch","based_on","name"]) else {
        throw PlayerIssue("Create a patch separately, then use its key in a lane.")
      }
      if let old = base?.patch, let changes = args["patch"] as? Object {
        guard old.pcm16 == nil, patch.pcm16 == nil,
              var fields = try JSONSerialization.jsonObject(with:JSONEncoder().encode(old)) as? Object else {
          throw PlayerIssue("Send PCM as a new patch.")
        }
        fields.merge(changes,uniquingKeysWith:{ _,new in new })
        patch = try JSONDecoder().decode(DrumPatch.self,from:JSONSerialization.data(withJSONObject:fields))
      }
      sample = try await Self.prepare { try RadioSample.patch(patch,name:label,key:key) }
    } else {
      guard base?.patch == nil else { throw PlayerIssue("Use the patch key as a lane sound or revise with patch fields.") }
      var loop = base?.loop ?? DrumLoop(beats:4,bpm:120,swing:0,lanes:[],sources:[])
      if let target = request.morph_to {
        guard let base, base.loop != nil, let other = lookup(target), let destination = other.loop,
              Set(args.keys).isSubset(of:["name","based_on","morph_to","cycles","bpm"]) else {
          throw PlayerIssue("Supply based_on and morph_to pattern keys with optional cycles, name and bpm.")
        }
        loop = try loop.morphing(from:base.name,into:destination,named:other.name,
                                 cycles:request.cycles ?? 4,tempo:request.bpm ?? loop.bpm)
      } else if loop.morph != nil && (request.beats != nil || request.swing != nil) {
        throw PlayerIssue("To change the length or swing, edit the source patterns and morph again.")
      }
      let changes = request.lanes ?? [], removed = Set(request.remove ?? [])
      guard changes.count <= 12, (request.remove?.count ?? 0) <= 12, Set(changes.map(\.name)).count == changes.count,
            removed.isSubset(of:loop.lanes.map(\.name)), removed.isDisjoint(with:changes.map(\.name)) else {
        throw PlayerIssue("Use unique lane names. Remove only existing lanes that are not being replaced.")
      }
      loop.beats = request.beats ?? loop.beats
      let resolved = try await resolveGrooves(changes,raw:args["lanes"] as? [Object] ?? [],loop:loop,
                                              library:library,active:active)
      loop.lanes.removeAll { removed.contains($0.name) }
      for lane in resolved {
        if let index = loop.lanes.firstIndex(where: { $0.name == lane.name }) { loop.lanes[index] = lane }
        else { loop.lanes.append(lane) }
      }
      loop.bpm = request.bpm ?? loop.bpm
      loop.swing = request.swing ?? loop.swing
      try loop.bindSources(saved:saved,lookup:lookup)
      guard try JSONEncoder().encode(loop).count <= 65536 else { throw PlayerIssue("Reduce the pattern to 64 KiB. Prefer a patch to PCM.") }
      let cut = RadioSampleBank.Cut(key:key,name:label,id:key,stem:nil,start_seconds:0,
                                    seconds:0,modified:nil,size:nil,title:"",artist:"",loop:loop)
      let songs = instrumentSources(cut,library:library,active:active)
      sample = try await Self.prepare { try RadioSample.instrument(cut,songs:songs) }
    }
    try Task.checkCancellation()
    _ = bank.store(sample.cut)
    pads[sample.cut.key] = sample
    var info = sample.cut.info
    info["peak"] = sample.peak
    info["onsets"] = sample.rhythm?.attacks.count
    if let loop = sample.cut.loop {
      let edits = loop.lanes.compactMap { lane -> Object? in
        guard let order = lane.order else { return nil }
        return ["name":lane.name,"slice_set":lane.sound,"order":order,"fit":lane.fit ?? true]
      }
      if !edits.isEmpty { info["slice_lanes"] = edits }
    }
    if let checks = sample.cut.loop?.concerns, !checks.isEmpty { info["tuning_checks"] = checks }
    return try Director.json(info)
  }

  func instrumentSources(_ cut: RadioSampleBank.Cut, library: Catalog, active: [String:Song]) -> [String:Song] {
    var songs = [String:Song]()
    for id in cut.trackIDs { songs[id] = active[id] ?? library.byID[id] }
    return songs
  }
}
