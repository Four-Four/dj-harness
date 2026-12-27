import Foundation

enum Groovebox {
  static let brief = """
    groovebox is your offline drum machine and sequencer. Design sounds with patch (voice and controls or a short wave cycle are cheaper than raw PCM). Combine voices, library/stem cuts and patches in lanes. Example {"name":"Air","beats":4,"lanes":[{"name":"metal","sound":"hat","grid":"..X...x...X...3."}]}. A pattern key alone in sampler on deck 5 loops at the lead tempo with independent hit pitch. Each pattern takes one pad. Use additional pads for separate EQ or sends. Sidechain sees channel 5 as a whole. Inspect or vary with based_on. You can prepare these at any time, preview with sample_bank hear_key when audio is available, rehearse in context and save via repertoire. Nothing plays until scheduled. Use your judgement.
    """
  static var fields: Object {
    let text: Object = ["type":"string"]
    func number(_ a: Double, _ b: Double) -> Object { ["type":"number","minimum":a,"maximum":b] }
    let unit = TransitionFX.unit
    let synth: Object = [
      "voice":["type":"string","enum":DrumPatch.Voice.allCases.map(\.rawValue)] as Object,
      "hz":number(20,4000),"start_hz":number(20,8000),"sweep_ms":number(1,1000),
      "attack_ms":number(0,500),"decay_ms":number(20,3000),"noise":unit,
      "cutoff_hz":number(60,20000),"drive":unit,
      "wave":["type":"array","minItems":4,"maxItems":128,"items":number(-1,1),
              "description":"One original periodic waveform cycle, evenly spaced. Defaults to tone."] as Object,
      "pcm16":["type":"string","maxLength":21848,"description":"Alternatively supply only base64 signed 16-bit LE mono PCM and sample_rate. Original one-shot, 20 ms to 8192 samples."] as Object,
      "sample_rate":["type":"integer","minimum":8000,"maximum":48000] as Object]
    let lane: Object = [
      "name":text,"sound":["type":"string","description":"A voice name, patch key or library cut key."] as Object,
      "grid":["type":"string","description":"x hit, X accent, 1–9 velocity, . rest. Repeats to fill beats. Spaces and | ignored."] as Object,
      "step_beats":number(1.0/64,4),"repeat_beats":number(0.25,16),
      "hits":["type":"array","items":SamplePattern.hitSchema,"minItems":1,"maxItems":64] as Object,
      "root":text,"gain":unit,"pan":number(-1,1),"choke":["type":"string","description":"Hits cut off earlier hits in this group."]]
    return [
      "name":["type":"string","maxLength":40] as Object,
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
    var name, based_on: String?
    var beats: Int?
    var bpm, swing: Double?
    var lanes: [DrumLoop.Lane]?
    var remove: [String]?
    var patch: DrumPatch?
  }
}

extension Director {
  func grooveboxTool() -> Object {
    tool("groovebox","List instruments with {}. Give name and either patch or lanes. Lane uses grid (default sixteenths) or timed hits like sampler. Defaults 4 beats, preview 120 bpm, lane gain 0.7. based_on alone reads a key. To make a new version send based_on with changed patch fields or complete replacement lanes by name, optional remove names. Returns a reusable sampler key. No playback.",Groovebox.fields,[])
  }
}

extension PassageStudio {
  func groovebox(_ arguments: Object, library: Catalog, active: [String:Song]) async throws -> String {
    var args = arguments
    args["clip_reports"] = nil
    let saved = bank.saved
    if args.isEmpty {
      let items = saved.reversed().filter(\.isInstrument).map { ["key":$0.key,"name":$0.name,"kind":$0.loop == nil ? "patch" : "pattern"] }
      return try Director.json(["instruments":items,"voices":DrumPatch.Voice.allCases.map(\.rawValue)] as Object)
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
    if request.based_on != nil {
      guard let base, base.isInstrument else { throw PlayerIssue("Use a patch or pattern key from groovebox.") }
      if args.count == 1 {
        var info = base.info
        if let loop = base.loop {
          info["swing"] = loop.swing
          info["lanes"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(loop.lanes))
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
      let changes = request.lanes ?? [], removed = Set(request.remove ?? [])
      guard changes.count <= 12, (request.remove?.count ?? 0) <= 12, Set(changes.map(\.name)).count == changes.count,
            removed.isSubset(of:loop.lanes.map(\.name)), removed.isDisjoint(with:changes.map(\.name)) else {
        throw PlayerIssue("Use unique lane names. Remove only existing lanes that are not being replaced.")
      }
      loop.lanes.removeAll { removed.contains($0.name) }
      for lane in changes {
        if let index = loop.lanes.firstIndex(where: { $0.name == lane.name }) { loop.lanes[index] = lane }
        else { loop.lanes.append(lane) }
      }
      loop.beats = request.beats ?? loop.beats
      loop.bpm = request.bpm ?? loop.bpm
      loop.swing = request.swing ?? loop.swing
      let keys = Set(loop.lanes.map(\.sound).filter { DrumPatch.Voice(rawValue:$0) == nil })
      loop.sources = try keys.sorted().map { id in
        guard let source = loop.sources.first(where:{ $0.key == id }) ?? lookup(id),
              source.loop == nil, source.masterIDs == nil else {
          throw PlayerIssue("Use a voice name, library or stem cut, or patch for \(id.prefix(40)). Place master cuts and other patterns on separate pads.")
        }
        return source
      }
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
    return try Director.json(info)
  }

  func instrumentSources(_ cut: RadioSampleBank.Cut, library: Catalog, active: [String:Song]) -> [String:Song] {
    var songs = [String:Song]()
    for id in cut.trackIDs { songs[id] = active[id] ?? library.byID[id] }
    return songs
  }
}
