import Foundation
import RadioBackend

extension DeckPassage {
  func credits(beat: Double, seconds: Int, monitor: PartMonitor?) -> [String] {
    // Do not credit a muted record as music heard by the DJ. Earlier
    // contributors to shared returns can still be present in the excerpt.
    let endBeat = beat + Double(seconds)/self.beat
    let heard = clips.enumerated().filter { i,clip in
      guard monitor?.includes(i) != false, Double(clip.part.start) < endBeat else { return false }
      return Double(clip.part.end) > beat || clip.part.shared == true
    }
    return Array(Set(heard.flatMap { $0.element.sample?.cut.trackIDs ?? [$0.element.song.id] })).sorted()
  }

  static let leadStemHelp = """
    lead_stems gives each lead's deck and 1-based part. sets lists cached full-track D/B/V/I handles, preferred first. using identifies the set driving stem_moves. For another version, specify stem_set on a replacement part. HPSS is approximate. jobs lists requested sets in worker order. eta_s estimates seconds until ready including earlier jobs, or null without enough timing data. A window_only job covers a short clip. No jobs start here.
    """
  static let toolHelp = """
    \(leadStemHelp)
    For example, to start the incoming lead at beat 64 with its drums and instruments, hold bass and vocals at zero, then introduce the bass over four beats and the vocal later, give that part stem_moves:[{"stem":"bass","beat":64,"gain":0},{"stem":"bass","beat":92,"gain":0},{"stem":"bass","beat":96,"gain":1},{"stem":"vocals","beat":64,"gain":0},{"stem":"vocals","beat":108,"gain":0},{"stem":"vocals","beat":112,"gain":1}]. Shape the outgoing part independently. Use passage beats, omit stem, and return the final lead to full before release.
    Keep one lead for a layer inside a track. Example parts [{"deck":1,"id":"LEAD","cue_seconds":64,"start":0,"end":32,"lead_beat":0},{"deck":3,"id":"OTHER","cue_seconds":8,"start":8,"end":24,"loop_beats":4,"moves":[{"beat":8,"low":0}]}]. Only leads occupy queue slots. Queue them in order. The last lead continues at release. next_start here follows the draft’s last lead. Use the live clock before arming.
    moves ramp in passage beats. For a drum swap use an isolated drums stem. Mute the original drums with stem_moves and restore them when the loop ends. Use moves[].low to shape the bass on each deck. Even a full cut can leave a second kick attack. rhythm_checks flags sustained open controls and large source pulse differences, including against muted original drums. Check inspect_beat in context. stem_moves like {"stem":"drums","beat":16,"gain":0} fade to the target by beat 16. Anchor the start to hold until then. Stem sends follow gain, fader and ducking before deck EQ. Shared returns use shared:true on contributors, timed echo/reverb sends and a common bus. Automate feedback and feedback_filter after closing a send. Leave time for the tail before passage end.
    Set duck on the target with source channel 1–5. For sustained vocal gaps use answer:{"source":1,"min_beats":1,"floor":0.1} on a non-lead part. One source must span it (up to 128 source beats). Reads the isolated stem or cached vocal before the fader. Check first_gaps_beats. A local response such as {"condition":"kick_conflict","source":2,"gain":0,"hold_beats":8,"ramp_beats":1} reacts during playback. Check for false triggers. Drift threshold is ms/beat. vocal_overlap needs isolated vocals or stem_moves on both. For energy_drop a backup loop can have normal_gain:0.
    For based_on, edits use 1-based parts. move merges by beat, remove_move deletes, remove_duck clears. edits:[{"part":2,"sample_key":"PAD","transpose":2}] keeps timing and sends. replace_part changes one pad, replacing deck 5 changes them all. remove_parts drops selected non-leads. full:true alone with based_on reads the draft. Use save_as to retain it in chat. if_stems_missing names a playable fallback with the same leads. Check the returned ID. Pending parts are watched automatically. revisit_stems adds other track IDs. On stem_updates, edits with stem_moves replace that part’s entire stem automation. Rehearse before choosing whether to schedule the new ID. A late replacement cannot displace a newer mix.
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
        "deck":["type":"integer","minimum":1,"maximum":5,"description":"1–4 tracks, stems or loops. 5 sampler only."] as Object,
        "id":["type":"string"], "start":beat, "end":beat,
        "cue_seconds":["type":"number","minimum":0,"description":"In the original recording, snapped to nearest beat when synced."] as Object,
        "lead_beat":["type":"integer","minimum":0,"description":"Optional queue lead change. Synced full tracks only, once per ID. First lead starts at 0. Keep each through the next lead and last through the end."] as Object,
        "loop_beats":["type":"integer","minimum":1,"maximum":64] as Object,
        "stem":["type":"string","enum":StemSet.parts] as Object, "stem_set":["type":"string"],
        "sync":["type":"boolean","description":"Default true. Pitch locked within ±6%. False plays a texture at native speed and exact cue."],
        "advance_ms":["type":"number","minimum":-50,"maximum":50,"description":"Positive plays earlier. Omit for first lead."] as Object,
        "moves":["type":"array","maxItems":32,"items":move,
          "description":"Smooth fader, EQ, filter, echo and reverb moves in increasing passage beats. Unspecified controls hold. Defaults gain 1 for leads or 0.35 otherwise, EQ 1, filter 0. Negative low-pass, positive high-pass. Set a move at start for initial values. Return final lead to full and dry."] as Object
      ]
    fields["response"] = LocalResponse.schema
    fields["stem_moves"] = StemMove.schema
    fields["duck"] = Duck.schema(pair:false)
    fields["answer"] = PhraseAnswer.schema
    fields["shared"] = ["type":"boolean"]
    fields["sampler"] = SamplePattern.schema
    fields.merge(TransitionFX.settings) { old,_ in old }
    let part: Object = ["type":"object","additionalProperties":false,"required":["deck","start","end"],
                        "description":"Include id and cue_seconds for a recording, or sampler for a saved cut.",
                        "properties":fields]
    return ["type":"array","minItems":0,"maxItems":24,"items":part,
      "description":"Use 1–24 parts for a new score. Parts use [start,end) in beats from 0. One part per deck at a time. Channel 5 supports four concurrent sample parts. Up to 6 minutes, 120 seconds of loop material before repeats."]
  }
}

extension Director {
  func passageTools(audio: Bool, live: Bool, stems: Bool = false) -> [Object] {
    let id: Object = ["type":"string"]
    let excerpt: Object = ["passage":id,"beat":["type":"number","minimum":0] as Object,
      "seconds":["type":"integer","minimum":1,"maximum":12] as Object,
      "solo_parts":PartMonitor.schema,"mute_parts":PartMonitor.schema]
    var tools = [
      sampleTool(audio:audio), grooveboxTool(),
      tool("check_plan","Dry run of proposed lead order, use_passages, use_auditions and final mix_intents. Include the outgoing lead. Checks cue conflicts and tempo recovery between choices. Does not check the live clock, reserve decks or change playback.",
        ["order":["type":"array","items":id,"maxItems":DJTurn.maxTracks+1] as Object,
         "use_passages":["type":"array","items":id] as Object,
         "use_auditions":["type":"array","items":id] as Object,
         "mix_intents":["type":"array","items":["type":"object"],"description":"Same directions as choose_tracks."] as Object],["order"]),
      tool("check_handoff","Measure a prepared passage locally. Start a few beats before the handoff. Returns attacks and prominent midrange parts without sending audio. Optional solo_parts or mute_parts by 1-based part number. No change to playback.",
        excerpt,
        ["passage","beat","seconds"]),
      layerSourcesTool,
      tool("compose_passage","Draft a solo effect, a layer or a multi-lead mix. Only lead_beat changes the main track. Use stem_moves on either or both leads for independent drums, bass, vocals and instruments. Use moves for EQ and sends, shared for a common bus, duck on the target, answer for gaps. Adapt a saved technique with bindings. based_on + full reads a draft. Edit by 1-based part number or replace parts by deck. replace_part keeps sibling pads. Returns next_start and lead_stems with cached sets and pending jobs. No playback.",
           ["parts":DeckPassage.partsSchema,"bus":SharedFX.schema,
            "technique":id,"bindings":TechniqueBinding.schema,"if_stems_missing":id,"revisit_stems":StemWatch.schema,
            "save_as":["type":"string","maxLength":48,"description":"Keep a copy under this name. Replaces the same name. Latest 16 in this chat."] as Object,
            "recall":["type":"string","description":"Use a saved arrangement as base instead of based_on. May supply replacement parts or edits."],
            "remove_parts":PartMonitor.schema,"replace_part":["type":"integer","minimum":1,"maximum":24] as Object,
            "based_on":id,"edits":PassageDraft.editsSchema,"full":["type":"boolean"],
            "chat_cues":MixChat.schema,"remove_decks":["type":"array","items":["type":"integer"]] as Object],[])
    ]
    let string = ["type":"string"], number = ["type":"number"]
    var review: Object = ["seconds":["type":"integer","minimum":1,"maximum":12] as Object,
      "recording":string,"start_seconds":number,"offset":["type":"integer"],
      "passage":string,"beat":number,"audition_id":string,"offset_seconds":number]
    review["evidence_id"] = ["type":"string","description":"UUID from recent_handoffs, master_checks or listener feedback. Use alone or with listen."]
    if audio { review["listen"] = ["type":"boolean"] }
    tools.append(tool("review_performance","No arguments lists recent handoffs, master bounds and 10 recordings per offset. Supply seconds for actual presented audio, ending now or at start_seconds + seconds. Recording ID alone lists track changes and times. Add seconds and start_seconds to review that recording. Compare with a passage at beat or audition_id at offset_seconds. For the last played passage, specifying beat without a start time aligns recent audio to that beat. Local measurements by default.",review,[]))
    tools.append(tool("repertoire","Persistent per library, across models and chats. Search query with optional offset. Save name + passage, audition_id or sample key. With key, groove_only:true saves reusable rhythm without audio. Include bpm for cuts in seconds. Pass the resulting item straight to a groovebox lane. Recall by item to prepare a fresh draft, pair or pad. Annotate replaces supplied notes, feedback or adapt fields.",
      ["action":["type":"string","enum":["search","save","recall","annotate","inspect"]] as Object,
       "query":string,"offset":["type":"integer"],"item":string,"name":string,"passage":string,
       "audition_id":string,"key":string,"bpm":number,"groove_only":["type":"boolean"],"band":GrooveBand.schema,"notes":string,"feedback":string,"adapt":string],[]))
    if audio {
      tools.append(tool("rehearse_passage","Hear the combined decks starting at beat. Optional solo_parts retains duck triggers, mute_parts also silences their triggers. 1-based draft parts. Uses the shared clip allowance.",
        excerpt,
        ["passage","beat","seconds"]))
    }
    if live {
      tools.append(arrangeTool)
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
      tools.append(tool("deck_status","Check next_start for earliest_cue_seconds or earliest_downbeat_seconds after scheduled music. opening_reservation gives the first track's deadline_seconds and remaining seconds_left on the render clock. See coverage in bars, lead_stems, playhead, render position, queue, scores and receipts. Refreshes scheduling IDs after a natural handover. compact omits score details and receipts."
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
  let jobs: RadioStems?
  var pendingIDs = Set<String>()
  init(chat: MixChat = MixChat(), bank: RadioSampleBank = RadioSampleBank(), jobs: RadioStems? = nil) {
    self.chat = chat
    self.bank = bank
    self.jobs = jobs
  }

  let rehearsals = RehearsalChecks()
  let recordingIndex = PerformanceLog.IndexCache()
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
      let files = RadioStems.available(song.url)
      row["cached_stems"] = files.keys.sorted()
      let sets = StemSet.list(song.url)
      if !sets.isEmpty { row["stem_sets"] = sets }
      row["separation"] = RadioStems.method(files)
      return row
    }]
  }

  func compose(_ args: Object, library: Catalog, active: [String:Song], known: (String)->Bool) async throws -> DeckPassage {
    let since = ContinuousClock.now
    if let item = args["technique"] as? String {
      guard args.keys.allSatisfy({ ["technique","bindings","full"].contains($0) }) else {
        throw PlayerIssue("Bind first, then edit the resulting draft.")
      }
      return try await adapt(item,bindings:args["bindings"],library:library,active:active,known:known)
    }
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
      if let raw = args["replace_part"] {
        guard let i = try? JSONDecoder().decode(Int.self,from:JSONSerialization.data(withJSONObject:raw,options:.fragmentsAllowed)),
              (1...original.parts.count).contains(i), original.parts[i-1].sampler != nil,
              rows.count == 1, rows[0]["sampler"] != nil, args["remove_parts"] == nil,
              args["edits"] == nil, args["remove_decks"] == nil else {
          throw PlayerIssue("Use replace_part on one existing sampler and supply exactly one complete channel 5 part.")
        }
        draft = original
        draft.parts[i-1] = try JSONDecoder().decode(PassageDraft.Part.self,from:JSONSerialization.data(withJSONObject:rows[0]))
      } else if let raw = args["remove_parts"] {
        guard args["edits"] == nil, args["remove_decks"] == nil, rows.isEmpty,
              let selected = try PartMonitor.read(["mute_parts":raw],count:original.parts.count),
              original.leads.allSatisfy({ selected.includes($0) }) else {
          throw PlayerIssue("Use remove_parts alone on a draft. Only remove non-lead layers.")
        }
        draft = original
        draft.parts = original.parts.enumerated().compactMap { selected.includes($0.offset) ? $0.element : nil }
      } else if let changes = args["edits"] {
        guard let edits = changes as? [Object], rows.isEmpty, args["remove_decks"] == nil else {
          throw PlayerIssue("Use edits alone or replace decks.")
        }
        guard edits.count <= 64 else { throw PlayerIssue("Use at most 64 edits.") }
        var padsByKey = [String:RadioSampleBank.Cut]()
        for edit in edits {
          if let key = edit["sample_key"] as? String {
            padsByKey[key] = try await pad(key,library:library,active:active).cut
          }
        }
        draft = try original.edited(edits,substitutions:padsByKey)
      } else {
        guard args["parts"] != nil || args["remove_decks"] != nil || args["chat_cues"] != nil || args["bus"] != nil || args["save_as"] != nil || args["revisit_stems"] != nil || recalled != nil else {
          throw PlayerIssue("Supply edits, replacement parts or full to read the score.")
        }
        let replacement = try JSONDecoder().decode([PassageDraft.Part].self,from:JSONSerialization.data(withJSONObject:rows))
        let remove = Set(args["remove_decks"] as? [Int] ?? []).union(replacement.map(\.deck))
        draft = PassageDraft(parts:original.parts.filter { !remove.contains($0.deck) } + replacement,bus:original.bus)
      }
    } else {
      guard args["edits"] == nil, args["remove_parts"] == nil, args["replace_part"] == nil, args["based_on"] == nil else { throw PlayerIssue("Edits require based_on.") }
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
    var extras: [String]?
    if let raw = args["revisit_stems"] {
      guard let ids = raw as? [String], ids.count <= StemAllowance.capacity, Set(ids).count == ids.count,
            ids.allSatisfy({ songs[$0] != nil || known($0) || sources.contains($0) }) else {
        throw PlayerIssue("Use distinct known track IDs for additional stem notifications.")
      }
      extras = ids
    }
    let baseWatch = (args["based_on"] as? String).flatMap { drafts[$0]?.revisit }
    let key = prefix + "-\(drafts.count+1)"
    // Keep rendered versions from the previous draft when only controls
    // changed. resolve rebuilds their timing if the new anchor has a new BPM.
    var samples = pads
    if let id = args["based_on"] as? String, let base = drafts[id] {
      for clip in base.clips {
        if let sample = clip.sample { samples[sample.cut.key] = sample }
      }
    }
    if let choice = args["if_stems_missing"] {
      try draft.validate()
      guard let id = choice as? String, let backup = drafts[id],
            backup.order == draft.leads.map({ draft.parts[$0].id }) else {
        throw PlayerIssue("Choose a prepared fallback with the same lead order.")
      }
      if try await Self.prepare({ try draft.missingStems(songs) }) {
        var fallback = backup
        fallback.fallbackFor = key
        let missing = draft.parts.filter { $0.stem != nil || $0.stem_moves?.isEmpty == false }.map(\.id)
        fallback.watchStems(since:since,inheriting:backup.revisit,
                            extras:Array(Set(missing + (extras ?? backup.revisit?.extras ?? []))))
        drafts[id] = fallback
        return fallback
      }
    }
    var plan = try await Self.prepare { try DeckPassage.resolve(key,draft,songs:songs,samples:samples) }
    if jobs != nil || baseWatch != nil || extras?.isEmpty == false {
      plan.watchStems(since:since,inheriting:baseWatch,extras:extras)
    }
    if let id = args["based_on"] as? String, let base = drafts[id] {
      plan.replaces = pendingIDs.contains(id) ? id : base.replaces
    }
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

  func plans(_ raw: Any?) throws -> [DeckPassage] {
    guard let raw else { return [] }
    guard let names = raw as? [String], names.count <= 4 else { throw PlayerIssue("Choose up to four passage IDs.") }
    let plans = names.compactMap { drafts[$0] }
    guard plans.count == names.count, Set(plans.map { $0.first.song.id }).count == names.count else {
      throw PlayerIssue("Use prepared passages with different starting tracks.")
    }
    return plans
  }

  func runs(_ raw: Any?) async throws -> [PassagePlayer] {
    try await prepareRuns(plans(raw))
  }

  func prepareRuns(_ plans: [DeckPassage]) async throws -> [PassagePlayer] {
    guard !plans.isEmpty else { return [] }
    let runs = try await Self.prepare { try plans.map(PassagePlayer.init) }
    for run in runs { run.references = rehearsals.references(for:run.score) }
    return runs
  }
}

extension PassageStudio {
  func stemRequests(_ ids: [String], jobs: RadioStems, checkOnly: Bool, set: StemSet? = nil, original: Bool = false, library: Catalog, active: [String:Song],
                    known: (String)->Bool) async throws -> [String:String] {
    guard ids.count <= StemAllowance.capacity else { throw PlayerIssue("Request up to \(StemAllowance.capacity) separations at a time.") }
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
    let batch = try await jobs.requestBatch(songs,checkOnly:checkOnly,set:set,original:original)
    return results.merging(batch) { _,value in value }
  }

  func perform(_ name: String, args: Object, dj: DJTurn, library: Catalog, active: [String:Song],
               allowance: Int, known: (String)->Bool) async throws -> (String,AudioComparison.Passage?) {
    if name == "compare_stems" {
      return try await compareStems(args,library:library,active:active,allowance:allowance,known:known)
    }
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
      let result = try await samples(args,library:library,active:active,allowance:allowance,known:known)
      if args["stem"] != nil, args["stem_set"] == nil, let id = args["id"] as? String, let song = active[id] ?? library.byID[id] {
        await dj.stems?.upgradeCached([song])
      }
      return result
    }
    if name == "layer_sources" {
      if args["stem"] != nil {
        let search = try StemSearch.parse(args) { known($0) || sources.contains($0) }
        let page = try await Self.prepare { try search.search(library,active:active,cache:library.analysisCache?.directory) }
        let rows = page["sources"] as? [Object] ?? []
        sources.formUnion(rows.compactMap { $0["id"] as? String })
        return (try Director.json(page),nil)
      }
      if ["bars","offset","limit","genre","key"].contains(where:{ args[$0] != nil }) {
        throw PlayerIssue("Supply stem to search ready phrases by key, genre, bars or page.")
      }
      return (try Director.json(sourceInfo(args,library:library,known:{ known($0) || sources.contains($0) })),nil)
    }
    if name == "compose_passage" {
      if let id = args["based_on"] as? String { try await importPending(id,dj:dj) }
      let base = (args["based_on"] as? String).flatMap { drafts[$0] }
      let full = args["full"] as? Bool == true
      let score: DeckPassage
      if full, let base, args.keys.allSatisfy({ $0 == "full" || $0 == "based_on" }) {
        score = base
      } else {
        score = try await compose(args,library:library,active:active,known:known)
      }
      var details = try score.report(basedOn:base,full:full)
      details["lead_stems"] = try await leadStems(score.leadSources)
      details["revisit_stems"] = score.revisit?.ids
      details["replaces"] = score.replaces
      if score.fallbackFor != nil { details["used_stem_fallback"] = true }
      if let base { details["window_check"] = try await rehearsals.verify(score,base:base) }
      let gaps = score.possibleGaps
      if !gaps.isEmpty { details["possible_gaps"] = gaps }
      let layers = score.layerChecks
      if !layers.isEmpty { details["layer_checks"] = layers }
      let tuning = score.tuningChecks
      if !tuning.isEmpty { details["tuning_checks"] = tuning }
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
      let updates = await dj.stemUpdates?(false) ?? []
      let layers = dj.sampleBank.recent.recentLayers
      var result = (try? JSONSerialization.jsonObject(with:Data(status.utf8)) as? Object) ?? ["status":status]
      let leads = LeadStemSource.status(result,library:library,active:active)
      guard compact || checks != nil || !updates.isEmpty || !layers.isEmpty || !leads.isEmpty else { return (status,nil) }
      if !leads.isEmpty { result["lead_stems"] = try await leadStems(leads) }
      if !updates.isEmpty { result["stem_updates"] = updates }
      if !layers.isEmpty { result["recent_layers"] = layers }
      if compact {
        result.removeValue(forKey:"recent")
        result.removeValue(forKey:"rendering_parts")
        if let plans = result["scheduled"] as? [Object] { result["scheduled"] = plans.compactMap { $0["passage"] as? String } }
        if let live = result["rendering"] as? Object { result["rendering"] = live["passage"] }
      }
      result["stems"] = checks
      if let jobs = dj.stems { result["stem_worker"] = await jobs.status }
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
      let receipt = await control(.arm(ready[0]))
      if receipt.hasPrefix("Scheduled") { pendingIDs.insert(key) }
      return (receipt,nil)
    }
    let local = name == "check_handoff"
    guard local || name == "rehearse_passage", let score = drafts[key],
          let seconds = args["seconds"] as? Int, (1...12).contains(seconds), local || seconds <= allowance,
          let position = args["beat"] as? NSNumber, CFGetTypeID(position) != CFBooleanGetTypeID(),
          (0...Double(score.draft.length)).contains(position.doubleValue) else {
      throw PlayerIssue("Check draft ID, start beat, length and remaining music clip allowance.")
    }
    let beat = position.doubleValue
    let monitor = try PartMonitor.read(args,count:score.clips.count)
    let take = try await rehearsals.take(score,beat:beat,seconds:seconds,monitor:monitor)
    let report = take.attacks, midrange = take.layers
    let audio = local ? nil : try AudioComparison.encode(take.pcm,seconds:seconds)
    var result: Object = ["passage":key,"beat":beat,"seconds":seconds,"rendered_attacks":report]
    result["midrange"] = midrange
    let outside = score.rhythmChecks.flatMap { check in
      check.offsets.isEmpty ? [check.listenBeat] : check.offsets.map(\.beat)
    }.filter { Double($0) < beat || Double($0) >= beat + Double(seconds)/score.beat }
    if !outside.isEmpty { result["rhythm_check_beats_outside_excerpt"] = Set(outside).sorted() }
    if let monitor { result[monitor.field] = monitor.parts.sorted() }
    guard let audio else { return (try Director.json(result),nil) }
    result["seconds_left"] = allowance-seconds
    result["clip"] = "next reply"
    let ids = score.credits(beat:beat,seconds:seconds,monitor:monitor)
    let selection = monitor.map { " · \($0.field) \($0.parts.sorted())" } ?? ""
    let label = "\(score.summary) · \(seconds)s from beat \(beat)" + selection
    let clip = AudioComparison.Passage(label:label,display:label,seconds:seconds,part:audio,
      trackIDs:ids,evidence:"Passage rehearsal \(key), beat \(beat), \(seconds)s" + selection)
    return (try Director.json(result),clip)
  }
}
