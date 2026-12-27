import Foundation
import RadioBackend

extension DeckPassage {
  static let brief = """
    You can also play four independent decks plus a dedicated polyphonic sampler (channel 5) on one beat clock. Decide what should stay audible as the lead changes. You might bring in a fragment of the next record early, let the old vocal answer it, or carry a rhythm across several records. If a drum loop has the kick you want, you can lower the main record’s low, let the drum layer carry the bass for a phrase, then hand it back using moves[].low. That is a musical option. Choose the timing and density yourself. An ordinary pair or a solo passage is fine when it serves the music.

    compose_passage builds a score without touching playback. For a solo effect you can use just one lead part. Each part (including a stem or loop) can automate filter, echo and reverb in moves at passage beat numbers, including fractional beats. Set echo_beats, feedback and decay_seconds on the part. For shared returns set shared:true on contributors, automate their echo/reverb sends, and control the common delay and room in bus. These tails can outlive any part until passage end. With duck on a target part, source is the actual channel number (1–5). For call and response, try ducking an answer from a vocal stem with band full, or let channel 5 trigger gentle kick ducking. You can rehearse and edit individual moves when listening is available. Its first lead is the live or a future record at cue_seconds. Beat 0 starts there. Parts can start and stop anywhere in the passage. Only lead_beat changes the track shown and continued in the queue. A repeated ID, sample, loop or cached stem can play underneath without taking a queue slot. The last lead continues from where you leave it. Queue the lead IDs in order. Respect protected passages. Use next_start to chain arrangements. In compose_passage it describes the last lead of that draft. In deck_status it follows the live and scheduled chain. For that id, earliest_cue_seconds and earliest_downbeat_seconds are the first usable beat and bar in the source after release and tempo recovery. Choose either or a later phrase. Allow preparation time on a moving lead. Refresh deck_status if needed.

    handoff_checks flag possible competing drum parts from the score. Percentages are settings. Omitted EQ bands are 100%, omitted filter is 0. Only the listed source → target routes apply at that beat. Check the actual switch with check_handoff (local, no audio upload) or a rehearsal covering both sides. rendered_attacks measures abrupt rises after processing. Other instruments can register too. Use it to locate suspect beats, never as proof of a clean mix or a double kick.

    For an existing queue, schedule_passage as soon as ready, before further research. For new leads, include use_passages with choose_tracks. Drafts expire after the turn. Use compose_passage save_as to keep a named arrangement in this chat, even without scheduling. You can rehearse any known anchor independently of the live queue. Later recall by name with full:true or replace decks (including the lead) and recheck the timing. Only schedule if it now fits. A proposed or scheduled mix may be superseded. Use the player's playback receipts for claims about what actually played. If a cue passes, revise it or leave playback alone.
    """
  static let use: Object = ["type":"array","items":["type":"string"],"maxItems":4,
    "description":"Schedule these prepared passage IDs on consecutive leads in the resulting queue. The player checks the current playhead. Do not also schedule a pair over the same leads."]

  static var partsSchema: Object {
    let unit: Object = ["type":"number","minimum":0,"maximum":1]
    let beat: Object = ["type":"integer","minimum":0,"maximum":768]
    let move: Object = ["type":"object","additionalProperties":false,"required":["beat"],
      "properties":["beat":["type":"number","minimum":0] as Object,"gain":unit,"low":unit,"mid":unit,"high":unit,
                    "filter":TransitionFX.sweep,"echo":unit,"reverb":unit,"feedback":TransitionFX.regen,
                    "feedback_filter":TransitionFX.sweep] as Object]
    var fields: Object = [
        "deck":["type":"integer","minimum":1,"maximum":5,"description":"1–4 records, stems or loops. 5 sampler only."] as Object,
        "id":["type":"string"], "start":beat, "end":beat,
        "cue_seconds":["type":"number","minimum":0,"description":"In the original recording, snapped to nearest beat when synced."] as Object,
        "lead_beat":["type":"integer","minimum":0,"description":"Optional queue lead change. Synced full records only, once per ID. First lead starts at 0. Keep each through the next lead and last through the end."] as Object,
        "loop_beats":["type":"integer","minimum":1,"maximum":64] as Object,
        "stem":["type":"string","enum":["vocals","drums","instruments","bass"]] as Object,
        "sync":["type":"boolean","description":"Default true. Pitch locked within ±6%. False plays a texture at native speed and exact cue."],
        "advance_ms":["type":"number","minimum":-50,"maximum":50,"description":"Positive plays earlier. Omit for first lead."] as Object,
        "moves":["type":"array","maxItems":32,"items":move,
          "description":"Smooth fader, EQ, filter, echo and reverb moves in increasing passage beats. Unspecified controls hold. Defaults gain 1 for leads or 0.35 otherwise, EQ 1, filter 0. Negative low-pass, positive high-pass. Set a move at start for initial values. Return final lead to full and dry."] as Object
      ]
    fields["stem_moves"] = StemMove.schema
    fields["duck"] = Duck.schema(pair:false)
    fields["shared"] = ["type":"boolean"]
    fields["sampler"] = SamplePattern.schema
    fields.merge(TransitionFX.settings) { old,_ in old }
    let part: Object = ["type":"object","additionalProperties":false,"required":["deck","start","end"],
                        "description":"Include id and cue_seconds for a recording, or sampler for a saved cut.",
                        "properties":fields]
    return ["type":"array","minItems":0,"maxItems":24,"items":part,
      "description":"Use 1–24 parts for a new score. Parts use [start,end) in beats from 0. One part per record deck at a time. Channel 5 supports four concurrent sample parts. Up to 6 minutes, 120 seconds of loop material before repeats."]
  }
}

extension Director {
  func passageTools(audio: Bool, live: Bool, stems: Bool = false) -> [Object] {
    let id: Object = ["type":"string"]
    var tools = [
      sampleTool(audio:audio), grooveboxTool(),
      tool("check_handoff","Measure a prepared passage locally. Start a few beats before the handoff. Returns the same attack measurements as rehearsal without sending audio. No change to playback.",
        ["passage":id,"beat":["type":"number","minimum":0] as Object,"seconds":["type":"integer","minimum":1,"maximum":12] as Object],
        ["passage","beat","seconds"]),
      tool("layer_sources","Find library samples, acapellas, tools or stems by query or tempo. Supply known ids to inspect cached stems for those recordings. Use special material as layers only.",
           ["query":id,"bpm":["type":"number"],"ids":["type":"array","items":id,"maxItems":12] as Object],[]),
      tool("compose_passage","Prepare parts with resolved cues. Revise based_on with edits by part (1-based position in that draft). move merges controls at beat or inserts. remove_move deletes by beat. Set duck on the target part to replace its route or remove_duck:true to clear it. Or send replacement parts by deck and optional remove_decks. Revisions return changed parts and next_start. full returns all timing and controls. based_on + full alone reads the draft.",
           ["parts":DeckPassage.partsSchema,"bus":SharedFX.schema,
            "save_as":["type":"string","maxLength":48,"description":"Keep a copy under this name. Replaces the same name. Latest 16 in this chat."] as Object,
            "recall":["type":"string","description":"Use a saved arrangement as base instead of based_on. May supply replacement parts or edits."],
            "based_on":id,"edits":PassageDraft.editsSchema,"full":["type":"boolean"],
            "chat_cues":MixChat.schema,"remove_decks":["type":"array","items":["type":"integer"]] as Object],[])
    ]
    let string = ["type":"string"], number = ["type":"number"]
    var review: Object = ["seconds":["type":"integer","minimum":1,"maximum":12] as Object,
      "recording":string,"start_seconds":number,"offset":["type":"integer"],
      "passage":string,"beat":number,"audition_id":string,"offset_seconds":number]
    if audio { review["listen"] = ["type":"boolean"] }
    tools.append(tool("review_performance","No arguments lists recent master bounds and 10 recordings per offset. Supply seconds for actual presented audio, ending now or at start_seconds + seconds. Recording ID alone lists track changes and times. Add seconds and start_seconds to review that recording. Compare with a passage at beat or audition_id at offset_seconds. For the last played passage, specifying beat without a start time aligns recent audio to that beat. Local measurements by default.",review,[]))
    tools.append(tool("repertoire","Persistent per library, across models and chats. Search query with optional offset. Save name + passage, audition_id or sample key (add bpm for groove). Recall by item to prepare a fresh draft, pair or pad. Annotate replaces supplied notes, feedback or adapt fields.",
      ["action":["type":"string","enum":["search","save","recall","annotate"]] as Object,
       "query":string,"offset":["type":"integer"],"item":string,"name":string,"passage":string,
       "audition_id":string,"key":string,"bpm":number,"notes":string,"feedback":string,"adapt":string],[]))
    if audio {
      tools.append(tool("rehearse_passage","Hear the combined decks starting at beat. Try another passage at the same beat to compare. Uses the shared clip allowance.",
        ["passage":id,"beat":["type":"number","minimum":0] as Object,"seconds":["type":"integer","minimum":1,"maximum":12] as Object],
        ["passage","beat","seconds"]))
    }
    if live {
      tools.append(tool("revise_passage","Change a rendering passage at a future whole beat after render_beat. Get its ID and parts from deck_status. Edits use compose_passage part numbers with move, remove_move, end, lead_beat or stem_moves. Targets must follow at_beat. Add layers with add_parts. Or exit_beats alone returns to the current lead over 1–16 beats, before the next lead change.",
        ["passage":id,"at_beat":["type":"integer"],"exit_beats":["type":"integer"],
         "edits":["type":"array","items":["type":"object"]] as Object,
         "add_parts":["type":"array","items":["type":"object"],"description":"Same fields as compose_passage parts. No new leads."] as Object],
        ["passage","at_beat"]))
      tools.append(tool("shape_delay","During a rendering passage from deck_status, reshape the shared delay or its 1-based private part number. Ramp either or both controls from current values, then hold over the score until changed or finished. Starts on the next unrendered audio. For precise throws plan moves in advance.",
        ["passage":id,"part":["type":"integer","minimum":1,"maximum":24] as Object,
         "feedback":TransitionFX.regen,"feedback_filter":TransitionFX.sweep,
         "beats":["type":"number","minimum":0.0625,"maximum":64] as Object],["passage"]))
      var checks: Object = ["compact":["type":"boolean"]]
      if stems { checks["stem_ids"] = ["type":"array","items":id] as Object }
      tools.append(tool("deck_status","Check next_start, playing and render positions, queue, scores and receipts. compact omits score details and receipts."
        + (stems ? " Include stem_ids to check readiness without starting jobs." : ""),checks,[]))
      tools.append(tool("schedule_passage","Arm a prepared score now on an existing queued sequence without changing transport. A replacement for the same anchor supersedes a pending score. Set cancel true to remove a pending score by ID.",
        ["passage":id,"chat_cues":MixChat.schema,"cancel":["type":"boolean"]],["passage"]))
    }
    return tools
  }
}

// Resolved cuts are immutable and shared by draft revisions. Each rehearsal
// and accepted run has its own playhead and channel effects.
final class PassageStudio {
  private let chat: MixChat
  let bank: RadioSampleBank
  var pads = [String:RadioSample]()
  init(chat: MixChat = MixChat(), bank: RadioSampleBank = RadioSampleBank()) {
    self.chat = chat
    self.bank = bank
  }

  var drafts = [String:DeckPassage]()
  var sources = Set<String>()
  private let prefix = String(UUID().uuidString.prefix(6))

  func sourceInfo(_ args: Object, library: Catalog, known: (String)->Bool) -> Object {
    let query = librarySearchText(args["query"] as? String ?? "")
    let bpm = args["bpm"] as? Double
    let ids = (args["ids"] as? [String] ?? []).prefix(12)
    let records: [Song]
    if !ids.isEmpty {
      records = ids.filter(known).compactMap { library.byID[$0] }
    } else {
      records = Array(library.material.keys.compactMap { library.byID[$0] }.filter { s in
        guard query.isEmpty || librarySearchText(s.artist+" "+s.title).contains(query) else { return false }
        if let bpm, let tempo = s.bpm, tempo > 0 { return (0.94...1.06).contains(bpm/tempo) }
        return true
      }.sorted { a,b in
        if let bpm { return abs((a.bpm ?? 0)-bpm) < abs((b.bpm ?? 0)-bpm) }
        return a.id < b.id
      }.prefix(12))
    }
    sources.formUnion(records.map(\.id))
    return ["sources":records.map { song -> Object in
      var row = song.djSummary
      row["material"] = library.material[song.id]?.rawValue ?? "recording"
      row["cached_stems"] = StemSeparationService.radioStems(for:song.url).keys.sorted()
      return row
    }]
  }

  func compose(_ args: Object, library: Catalog, active: [String:Song], known: (String)->Bool) async throws -> DeckPassage {
    let input = args["parts"] as? [Object] ?? []
    guard (args["parts"] == nil || args["parts"] is [Object]), input.count <= 24 else { throw PlayerIssue("Supply valid parts.") }
    let rows = try await sampleRows(input,library:library,active:active)
    guard rows.allSatisfy({ $0["id"] != nil && $0["cue_seconds"] != nil }) else {
      throw PlayerIssue("Each recording needs id and cue_seconds. For a sample provide sampler with a saved key instead.")
    }
    var draft: PassageDraft
    let recalled = bank.phrases.first { $0.name == args["recall"] as? String }
    guard args["recall"] == nil || (recalled != nil && args["based_on"] == nil) else {
      throw PlayerIssue("Choose one saved phrase by name from sample_bank or a current draft ID with based_on.")
    }
    if let original = recalled?.draft ?? (args["based_on"] as? String).flatMap({ drafts[$0]?.draft }) {
      if let changes = args["edits"] {
        guard let edits = changes as? [Object], rows.isEmpty, args["remove_decks"] == nil else {
          throw PlayerIssue("Use edits alone or replace decks.")
        }
        draft = try original.edited(edits)
      } else {
        guard args["parts"] != nil || args["remove_decks"] != nil || args["chat_cues"] != nil || args["bus"] != nil || args["save_as"] != nil || recalled != nil else {
          throw PlayerIssue("Supply edits, replacement parts or full to read the score.")
        }
        let replacement = try JSONDecoder().decode([PassageDraft.Part].self,from:JSONSerialization.data(withJSONObject:rows))
        let remove = Set(args["remove_decks"] as? [Int] ?? []).union(replacement.map(\.deck))
        draft = PassageDraft(parts:original.parts.filter { !remove.contains($0.deck) } + replacement,bus:original.bus)
      }
    } else {
      guard args["edits"] == nil, args["based_on"] == nil else { throw PlayerIssue("Edits require based_on.") }
      draft = try PassageDraft.decode(rows)
    }
    if let bus = args["bus"] {
      guard bus is Object else { throw PlayerIssue("Use an object for the shared effects bus.") }
      draft.bus = try JSONDecoder().decode(SharedFX.self,from:JSONSerialization.data(withJSONObject:bus))
    }
    if let recalled {
      sources.formUnion(recalled.draft.parts.map(\.id))
      for cut in recalled.cuts where pads[cut.key] == nil && draft.parts.contains(where: { $0.sampler?.key == cut.key }) {
        if cut.isInstrument {
          let songs = instrumentSources(cut,library:library,active:active)
          pads[cut.key] = try await Self.prepare { try RadioSample.instrument(cut,songs:songs) }
          continue
        }
        if cut.masterIDs != nil {
          _ = try await pad(cut.key,library:library,active:active)
          continue
        }
        guard let s = active[cut.id] ?? library.byID[cut.id] else { throw PlayerIssue("Saved sample source unavailable.") }
        pads[cut.key] = try await Self.prepare {
          try RadioSample.read(s,name:cut.name,stem:cut.stem,start:cut.start_seconds,seconds:cut.seconds,saved:cut)
        }
      }
    }
    var songs = [String:Song]()
    for part in draft.parts {
      if let key = part.sampler?.key, let cut = pads[key]?.cut, cut.isInstrument {
        songs.merge(instrumentSources(cut,library:library,active:active),uniquingKeysWith:{ a,_ in a })
        continue
      }
      guard part.sampler != nil || known(part.id) || sources.contains(part.id), let s = active[part.id] ?? library.byID[part.id],
            part.lead_beat == nil || library.material[part.id] == nil else {
        throw PlayerIssue("Use known recording IDs. Stems, samples and DJ tools are layers only.")
      }
      songs[s.id] = s
    }
    let key = prefix + "-\(drafts.count+1)"
    // Keep rendered versions from the previous draft when only controls
    // changed. resolve rebuilds their timing if the new anchor has a new BPM.
    var samples = pads
    if let id = args["based_on"] as? String, let base = drafts[id] {
      for clip in base.clips {
        if let sample = clip.sample, sample.cut.loop != nil { samples[sample.cut.key] = sample }
      }
    }
    var plan = try await Self.prepare { try DeckPassage.resolve(key,draft,songs:songs,samples:samples) }
    plan.chatCues = chat.cues(args["chat_cues"],beats:draft.length)
    try Task.checkCancellation()
    if let name = args["save_as"] as? String { try bank.save(plan,as:name) }
    drafts[key] = plan
    return plan
  }

  static func prepare<T>(_ work: @escaping () throws -> T) async throws -> T {
    let job = Task.detached(priority:.userInitiated) { try work() }
    return try await withTaskCancellationHandler(operation:{ try await job.value },onCancel:{ job.cancel() })
  }

  func runs(_ raw: Any?) async throws -> [PassagePlayer] {
    guard let raw else { return [] }
    guard let names = raw as? [String], names.count <= 4 else { throw PlayerIssue("Choose up to four passage IDs.") }
    let plans = names.compactMap { drafts[$0] }
    guard plans.count == names.count, Set(plans.map { $0.first.song.id }).count == names.count else {
      throw PlayerIssue("Use prepared passages with different starting records.")
    }
    return try await Self.prepare { try plans.map(PassagePlayer.init) }
  }
}

extension PassageStudio {
  func stemRequests(_ ids: [String], jobs: RadioStems, checkOnly: Bool, library: Catalog, active: [String:Song],
                    known: (String)->Bool) async throws -> [String:String] {
    guard !ids.isEmpty, Set(ids).count == ids.count else { throw PlayerIssue("Supply distinct recording IDs.") }
    // A stale lookup must not hide the live clock or other readiness results.
    // Validate a preparation batch in full before starting its first job.
    var results = [String:String]()
    var songs = [Song]()
    for id in ids {
      guard known(id) || sources.contains(id), let song = active[id] ?? library.byID[id] else {
        if !checkOnly { throw PlayerIssue("Supply a known recording ID.") }
        results[id] = "Supply a known recording ID."
        continue
      }
      songs.append(song)
    }
    for song in songs {
      try Task.checkCancellation()
      results[song.id] = await jobs.request(song,checkOnly:checkOnly)
    }
    return results
  }

  func perform(_ name: String, args: Object, dj: DJTurn, library: Catalog, active: [String:Song],
               allowance: Int, known: (String)->Bool) async throws -> (String,AudioComparison.Passage?) {
    if name == "revise_passage" {
      return (try await revise(args,dj:dj,library:library,active:active,known:known),nil)
    }
    if name == "shape_delay", let control = dj.deckControl {
      let edit = try JSONDecoder().decode(DelayEdit.self,from:JSONSerialization.data(withJSONObject:args))
      try edit.validate()
      return (await control(.delay(edit)),nil)
    }
    if name == "groovebox" {
      return (try await groovebox(args,library:library,active:active),nil)
    }
    if name == "sample_bank" {
      return try await samples(args,library:library,active:active,allowance:allowance,known:known)
    }
    if name == "layer_sources" {
      return (try Director.json(sourceInfo(args,library:library,known:known)),nil)
    }
    if name == "compose_passage" {
      let base = (args["based_on"] as? String).flatMap { drafts[$0] }
      let full = args["full"] as? Bool == true
      let score: DeckPassage
      if full, let base, args.keys.allSatisfy({ $0 == "full" || $0 == "based_on" }) {
        score = base
      } else {
        score = try await compose(args,library:library,active:active,known:known)
      }
      var details = try score.report(basedOn:base,full:full)
      let checks = score.handoffChecks
      if !checks.isEmpty { details["handoff_checks"] = checks }
      details["saved_as"] = args["save_as"] as? String
      if let control = dj.deckControl {
        let issue = await control(.validate([score]))
        if issue.hasPrefix("Rejected") { details["timing_warning"] = issue }
      }
      return (try Director.json(details),nil)
    }
    if name == "deck_status", let control = dj.deckControl {
      var checks: [String:String]?
      if let raw = args["stem_ids"] {
        guard let jobs = dj.stems, let ids = raw as? [String] else { throw PlayerIssue("Supply stem_ids as recording IDs.") }
        if !ids.isEmpty {
          checks = try await stemRequests(ids,jobs:jobs,checkOnly:true,library:library,active:active,known:known)
        }
      }
      let status = await control(.status)
      let compact = args["compact"] as? Bool == true
      guard compact || checks != nil else { return (status,nil) }
      var result = (try? JSONSerialization.jsonObject(with:Data(status.utf8)) as? Object) ?? ["status":status]
      if compact {
        result.removeValue(forKey:"recent")
        result.removeValue(forKey:"rendering_parts")
        if let plans = result["scheduled"] as? [Object] { result["scheduled"] = plans.compactMap { $0["passage"] as? String } }
        if let live = result["rendering"] as? Object { result["rendering"] = live["passage"] }
      }
      result["stems"] = checks
      return (try Director.json(result),nil)
    }
    guard let key = args["passage"] as? String else { throw PlayerIssue("Supply a prepared passage ID.") }
    if name == "schedule_passage", let control = dj.deckControl {
      if args["cancel"] as? Bool == true { return (await control(.cancel(key)),nil) }
      if let cues = args["chat_cues"], var plan = drafts[key] {
        plan.chatCues = chat.cues(cues, beats:plan.draft.length)
        drafts[key] = plan
      }
      let ready = try await runs([key])
      try Task.checkCancellation()
      return (await control(.arm(ready[0])),nil)
    }
    let local = name == "check_handoff"
    guard local || name == "rehearse_passage", let score = drafts[key],
          let seconds = args["seconds"] as? Int, (1...12).contains(seconds), local || seconds <= allowance,
          let position = args["beat"] as? NSNumber, CFGetTypeID(position) != CFBooleanGetTypeID(),
          (0...Double(score.draft.length)).contains(position.doubleValue) else {
      throw PlayerIssue("Check draft ID, start beat, length and remaining music clip allowance.")
    }
    let beat = position.doubleValue
    let (report,audio) = try await Self.prepare { () -> (Object,Object?) in
      let start = Int((beat*score.beat*MixDeck.hz).rounded())
      let review = AttackReview(start:start,count:seconds*Int(MixDeck.hz),period:score.beat*MixDeck.hz)
      let pcm = try PassagePlayer.excerpt(score,beat:beat,seconds:seconds,review:review)
      return (review.report,local ? nil : try AudioComparison.encode(pcm,seconds:seconds))
    }
    var result: Object = ["passage":key,"beat":beat,"seconds":seconds,"rendered_attacks":report]
    guard let audio else { return (try Director.json(result),nil) }
    result["seconds_left"] = allowance-seconds
    result["clip"] = "next reply"
    let ids = Array(Set(score.clips.flatMap { $0.sample?.cut.trackIDs ?? [$0.song.id] })).sorted()
    let label = "\(score.summary) · \(seconds)s from beat \(beat)"
    let clip = AudioComparison.Passage(label:label,display:label,seconds:seconds,part:audio,
      trackIDs:ids,evidence:"Passage rehearsal \(key), beat \(beat), \(seconds)s")
    return (try Director.json(result),clip)
  }
}
