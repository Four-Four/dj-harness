import Foundation

extension Director {
  var comparisonTool: Object {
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
    return tool("compare_transitions",
      "Render 2–4 alternatives locally and return measurements only. Use variants [{passage, beat, edits?},…] or set from and to for all variants and vary pair controls. Empty pair variant = default. Set offset_seconds to compare the same instant. No queue change.",
      ["from":["type":"string"],"to":["type":"string"],
       "seconds":["type":"integer","minimum":1,"maximum":12] as Object,
       "variants":["type":"array","minItems":2,"maxItems":4,"items":option] as Object],
      ["seconds","variants"])
  }
}

struct TransitionComparison {
  static let brief = """
    On decks 1–4, including leads, stem_moves on a record part can change drums, bass, vocals or instruments without spending another deck. Check cached_stems via layer_sources. Use request_stems if available. A move like {"stem":"drums","beat":16,"gain":0} fades those drums out by beat 16 from their last setting. Anchor the starting beat to hold until then. Echo and reverb sends follow stem gain, deck fader and ducking, before deck EQ. The last lead returns to the original mix after the passage.
    compare_transitions privately measures 2–4 versions. For a draft, try variants [{"passage":"ID","beat":12},{"passage":"ID","beat":12,"edits":[{"part":1,"move":{"beat":16,"low":0}}]}]. Or supply from, to and pair variants [{},{"bass_in":0.8}]. Use returned passage IDs with use_passages or pair IDs with use_auditions. If listening is available, rehearse_passage or audition_transition with based_on can hear a selected window. Measurements alone never mean you heard it. Choose freely, including intentional overlaps or no comparison.
    """
  var rows = [Object]()
  var takes = [String:TransitionTake]()

  var response: Object {
    ["variants":rows,"audio_sent":false,
     "basis":"Only the specified windows. Bass overlap = two channels below 130 Hz above -40 dBFS within 18 dB of the strongest low band. Voice overlap estimates source activity on audible channels, before shared FX. Unknown is not zero. Attacks may be other percussion. Level change compares first and last 0.5s RMS. Event times relative to passage or overlap start. gap_ms positive = incoming late before EQ."]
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
    guard (0...Double(passage.draft.length)).contains(beat), (1...12).contains(seconds) else {
      throw PlayerIssue("Check the passage beat and window length.")
    }
    return try await PassageStudio.prepare {
      let first = Int((beat*passage.beat*MixDeck.hz).rounded())
      let review = AttackReview(start:first,count:Int(MixDeck.hz)*seconds,period:passage.beat*MixDeck.hz)
      let meter = ComparisonMeter(start:first,seconds:seconds)
      review.comparison = meter
      let pcm = try PassagePlayer.excerpt(passage,beat:beat,seconds:seconds,review:review)
      try meter.passage(passage)
      var row = measures(review.report,meter.report)
      row.merge(ComparisonMeter.output(pcm)) { _,new in new }
      row["passage"] = passage.name
      row["beat"] = beat
      row["seconds"] = seconds
      return row
    }
  }

  // One private player at a time keeps the other producers responsive.
  // Return errors per take. A failed edit must never turn into a default take.
  static func run(_ args: Object, studio: PassageStudio, library: Catalog, active: [String:Song],
                  current: Song?, playback: Playhead, next: String?, firstID: Int,
                  known: (String)->Bool) async throws -> Self {
    guard let length = args["seconds"] as? NSNumber, CFGetTypeID(length) != CFBooleanGetTypeID(),
          let seconds = Int(exactly:length.doubleValue), (1...12).contains(seconds),
          let variants = args["variants"] as? [Object], (2...4).contains(variants.count) else {
      throw PlayerIssue("Supply 2–4 variants and 1–12 whole seconds.")
    }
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
          row = try await inspect(score,beat:beat.doubleValue,seconds:seconds)
        }
      } catch {
        try Task.checkCancellation()
        row = ["error":(error as? PlayerIssue)?.localizedDescription ?? "Cannot render this version."]
      }
      row["variant"] = index+1
      result.rows.append(row)
    }
    return result
  }
}
