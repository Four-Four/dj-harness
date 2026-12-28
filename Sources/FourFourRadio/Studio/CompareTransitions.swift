import Foundation

extension Director {
  func comparisonTool(audio: Bool) -> Object {
    let number = ["type":"number"]
    let option: Object = ["type":"object","additionalProperties":false,"properties":[
      "passage":["type":"string"],"beat":number,
      "edits":["type":"array","items":["type":"object"] as Object,"description":"Same part edits as compose_passage. Leaves the base intact."] as Object,
      "arrangement":MixArrangement.schema,
      "advance_ms":["type":"number","minimum":-15,"maximum":15,"description":"Positive plays incoming earlier."] as Object,
      "bass_in":["type":"number","minimum":0.5,"maximum":0.95] as Object,
      "bass_out":["type":"number","minimum":0.2,"maximum":0.8] as Object,
      "style":["type":"string","enum":["automatic","fade","cut"]] as Object,
      "offset_seconds":number,"focus":["type":"string","enum":["bass","middle","start","end"]] as Object,
      "mix_intents":MixIntent.directions(includingFX:false)] as Object]
    var fields: Object = ["from":["type":"string"],"to":["type":"string"],
      "seconds":["type":"integer","minimum":1,"maximum":12] as Object,
      "variants":["type":"array","minItems":2,"maxItems":4,"items":option] as Object]
    if audio {
      fields["listen"] = ["type":"boolean","description":"Hear RMS-matched copies next reply. Uses seconds × variants from the shared allowance."]
    }
    return tool("compare_transitions",
      "Measure 2–4 versions locally. Use variants [{passage, beat, edits?},…] or set from and to and vary pair controls. Empty pair variant = default. Set offset_seconds to compare the same instant. No queue change.",
      fields,["seconds","variants"])
  }
}

struct TransitionComparison {
  static let brief = """
    On decks 1–4, including leads, stem_moves on a record part can change drums, bass, vocals or instruments without spending another deck. Check cached_stems via layer_sources. Use request_stems if available. A move like {"stem":"drums","beat":16,"gain":0} fades those drums out by beat 16 from their last setting. Anchor the starting beat to hold until then. Echo and reverb sends follow stem gain, deck fader and ducking, before deck EQ. The last lead returns to the original mix after the passage.
    compare_transitions privately measures 2–4 versions. For a draft, try variants [{"passage":"ID","beat":12},{"passage":"ID","beat":12,"edits":[{"part":1,"move":{"beat":16,"low":0}}]}]. Or supply from, to and pair variants [{},{"bass_in":0.8}]. Use returned passage IDs with use_passages or pair IDs with use_auditions. If listen is available, listen:true sends all variants together at matched mono RMS for the next reply. Use the original levels in the measurements for gain decisions. Keep seconds × variants within the clip allowance. Measurements alone never mean you heard it. Choose freely, including intentional overlaps or no comparison.
    """
  var rows = [Object]()
  var clips = [AudioComparison.Passage]()
  var listeningIssue: String?
  var takes = [String:TransitionTake]()

  var response: Object {
    var result: Object = ["variants":rows,
     "basis":"Only the specified windows. Bass overlap = two channels below 130 Hz above -40 dBFS within 18 dB of the strongest low band. Voice overlap estimates source activity on audible channels, before shared FX. Unknown is not zero. Attacks may be other percussion. Level change compares first and last 0.5s RMS. Event times relative to passage or overlap start. gap_ms positive = incoming late before EQ."]
    if clips.isEmpty { result["audio_sent"] = false }
    else { result["clips_for_next_reply"] = clips.count }
    result["listening_issue"] = listeningIssue
    return result
  }

  private static func measures(_ attacks: Object?, _ report: Object?) -> Object {
    var row = report ?? [:]
    for key in ["beats_checked","beats_with_multiple_attacks","median_attack_spread_ms"] {
      row[key] = attacks?[key]
    }
    if let overlap = attacks?["overlap_beats"] as? [Int] {
      row["multiple_attack_beats"] = Array(overlap.prefix(8))
    }
    return row
  }

  static func inspect(_ passage: DeckPassage, beat: Double, seconds: Int) async throws -> Object {
    let take = try await RehearsalChecks().take(passage,beat:beat,seconds:seconds,monitor:nil,compare:true)
    return try await report(take)
  }

  private static func report(_ take: RehearsalChecks.Take) async throws -> Object {
    try await PassageStudio.prepare {
      var row = measures(take.attacks,take.comparison)
      row.merge(ComparisonMeter.output(take.pcm)) { _,new in new }
      row["passage"] = take.id
      row["beat"] = take.beat
      row["seconds"] = take.seconds
      return row
    }
  }

  // One private player at a time keeps the other producers responsive.
  // Return errors per take. A failed edit must never turn into a default take.
  static func run(_ args: Object, studio: PassageStudio, library: Catalog, active: [String:Song],
                  current: Song?, playback: Playhead, next: String?, firstID: Int, allowance: Int = 0,
                  known: (String)->Bool) async throws -> Self {
    guard let length = args["seconds"] as? NSNumber, CFGetTypeID(length) != CFBooleanGetTypeID(),
          let seconds = Int(exactly:length.doubleValue), (1...12).contains(seconds),
          let variants = args["variants"] as? [Object], (2...4).contains(variants.count) else {
      throw PlayerIssue("Supply 2–4 variants and 1–12 whole seconds.")
    }
    let listen = (args["listen"] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
    let needed = variants.count * seconds
    guard !listen || needed <= allowance else {
      throw PlayerIssue("This comparison needs \(needed) clip seconds. Shorten the windows or omit listen.")
    }
    var listening = [ListeningComparison.Candidate]()
    var pair: (Song,Song)?
    if args["from"] != nil || args["to"] != nil {
      guard let a = args["from"] as? String, let b = args["to"] as? String, a != b, known(a), known(b),
            library.material[a] == nil, library.material[b] == nil,
            let out = active[a] ?? library.byID[a], let incoming = active[b] ?? library.byID[b] else {
        throw PlayerIssue("Choose two distinct known records for this comparison.")
      }
      if current?.id == a, !playback.mix.isEmpty { throw PlayerIssue("This handover has already started.") }
      pair = (out,incoming)
    }
    var result = Self()
    for (index,option) in variants.enumerated() {
      try Task.checkCancellation()
      var row: Object
      do {
        if let (a,b) = pair {
          let fields: Set<String> = ["bass_in","bass_out","advance_ms","arrangement","style","focus","offset_seconds","mix_intents"]
          guard fields.isSuperset(of:option.keys) else { throw PlayerIssue("Use only pair controls with from and to.") }
          var params = option
          params["seconds"] = seconds
          let request = try TransitionAudition.Request(params,remaining:seconds,source:a,destination:b,enabled:true)
          let live = current?.id == a.id ? playback : nil
          let take = try await TransitionAudition.render(request,from:a,to:b,live:live,enabled:true,
                                                        scheduled:next == b.id ? live?.schedule : nil,measureOnly:true)
          let id = "mix-\(firstID+result.takes.count)"
          result.takes[id] = take.take
          if listen, let pcm = take.comparisonPCM {
            // A preview can extend outside the mix itself at either end.
            let mix = take.take.mix, overlap = mix.overlap
            let aStart = mix.exit+take.offset
            let bStart = overlap.entry+max(0,take.offset)*overlap.rate
            let end = take.offset+Double(seconds)
            let bEnd = overlap.entry+max(0,end)*max(1,overlap.rate)
            let aRanges = a.mixIntent.protected + (request.edits[a.id]?.protected ?? [])
            let bRanges = b.mixIntent.protected + (request.edits[b.id]?.protected ?? [])
            if !aRanges.contains(where:{ $0.overlaps(aStart..<(aStart+Double(seconds))) }),
               !bRanges.contains(where:{ $0.overlaps(bStart..<bEnd) }) {
              listening.append(.init(pcm:pcm,label:"\(id) · \(a.title) → \(b.title) · offset \(take.offset)s",
                                     tracks:[a.id,b.id],seconds:seconds))
            }
          }
          row = measures(take.attacks,take.comparison)
          row["audition_id"] = id
          row["seconds"] = seconds
          row["offset_seconds"] = take.offset
          row["gap_ms"] = take.measured?["gap_ms"]
          row["timing_status"] = take.measured?["status"]
          row["matched"] = take.take.mix.overlap.matched
          row["duration_seconds"] = take.take.mix.overlap.seconds
          row["exit_seconds"] = take.take.mix.exit
          row["entry_seconds"] = take.take.mix.entry
          if take.take.mix.overlap.beats > 0 { row["overlap_beats"] = take.take.mix.overlap.beats }
          row["style"] = take.take.mix.overlap.style.rawValue
          row["arrangement"] = take.take.mix.overlap.arrangement.rawValue
        } else {
          guard Set(["passage","beat","edits"]).isSuperset(of:option.keys),
                let id = option["passage"] as? String, var score = studio.drafts[id],
                let beat = option["beat"] as? NSNumber, CFGetTypeID(beat) != CFBooleanGetTypeID() else {
            throw PlayerIssue("Use a draft passage ID, beat and optional edits.")
          }
          if let edits = option["edits"] {
            score = try await studio.compose(["based_on":id,"edits":edits],library:library,active:active,known:known)
          }
          let take = try await studio.rehearsals.take(score,beat:beat.doubleValue,seconds:seconds,monitor:nil,compare:true)
          row = try await report(take)
          if listen {
            let ids = score.credits(beat:take.beat,seconds:seconds,monitor:nil)
            listening.append(.init(pcm:take.pcm,label:"\(score.name) · beat \(take.beat)",tracks:ids,seconds:seconds))
          }
        }
      } catch {
        try Task.checkCancellation()
        row = ["error":(error as? PlayerIssue)?.localizedDescription ?? "Cannot render this version."]
      }
      row["variant"] = index+1
      result.rows.append(row)
    }
    if listen {
      if listening.count == variants.count {
        do {
          let matches = try await PassageStudio.prepare { try ListeningComparison.match(listening) }
          result.clips = matches.map(\.clip)
          for i in matches.indices { result.rows[i]["preview_gain_db"] = matches[i].gainDB }
        } catch {
          try Task.checkCancellation()
          result.listeningIssue = "No audio prepared. " + error.localizedDescription
        }
      } else { result.listeningIssue = "One or more versions failed or covered protected audio. No clips prepared." }
    }
    return result
  }
}
