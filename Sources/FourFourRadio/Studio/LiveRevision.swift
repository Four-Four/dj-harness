import Foundation

/// Cross the producer queue with a value snapshot only. No running decoder
/// or active effects processor can escape through the control interface.
final class LiveSnapshot: @unchecked Sendable {
  let name: String
  private let lock = NSLock()
  private var stored: DeckPassage?
  init(_ name: String) { self.name = name }
  func supply(_ score: DeckPassage) { lock.withLock { stored = score } }
  var score: DeckPassage? { lock.withLock { stored } }
}

struct LiveRevision {
  let base: String
  let frame: Int
  let replacement: PassagePlayer

  // Pin controls at the join so replacing a later ramp cannot change the
  // instantaneous level of an already playing voice.
  static func draft(_ base: DeckPassage, beat: Int, edits: [Object], extra: [PassageDraft.Part]) throws -> PassageDraft {
    guard beat > 0, beat <= base.draft.length, edits.count <= 64, !edits.isEmpty || !extra.isEmpty,
          extra.allSatisfy({ $0.start >= beat && $0.lead_beat == nil }) else {
      throw PlayerIssue("Edit a future beat of the running score. Added layers must start there or later.")
    }
    var draft = base.draft
    let t = Double(beat), scale = base.beat*MixDeck.hz, frame = Int((t*scale).rounded())
    var changed = Set<Int>(), stems = Set<Int>()
    for edit in edits {
      guard Set(edit.keys).isSubset(of:["part","end","lead_beat","move","remove_move","stem_moves"]),
            let number = edit["part"] as? Int, (1...draft.parts.count).contains(number) else {
        throw PlayerIssue("Use a part number and end, lead_beat, move, remove_move or stem_moves.")
      }
      let i = number-1, p = draft.parts[i]
      guard p.end >= beat, p.sampler == nil || edit["end"] == nil,
            (edit["end"] as? Int ?? p.end) > beat else {
        throw PlayerIssue("Only resize a continuing record or loop. Fade layers to zero to remove them.")
      }
      if let lead = edit["lead_beat"] {
        guard let old = p.lead_beat, old > beat, let new = lead as? Int, new > beat else {
          throw PlayerIssue("Only a future lead change can move. Keep lead order.")
        }
      }
      if let move = edit["move"] as? Object {
        guard let pos = (move["beat"] as? NSNumber)?.doubleValue, pos > t, move["feedback"] == nil, move["feedback_filter"] == nil else {
          throw PlayerIssue("Control targets must follow at_beat. For delay feedback use shape_delay.")
        }
        changed.insert(i)
      }
      if let removal = edit["remove_move"] {
        guard let pos = (removal as? NSNumber)?.doubleValue, pos > t else { throw PlayerIssue("Remove only future moves.") }
        // A continuing echo inherits its delay line and feedback automation.
        // Deleting that automation from the draft would diverge from playback.
        if p.start < beat, let move = p.moves?.first(where:{ $0.beat == pos }),
           move.feedback != nil || move.feedback_filter != nil {
          throw PlayerIssue("Use shape_delay to change feedback on a running deck.")
        }
        changed.insert(i)
      }
      if let rows = edit["stem_moves"] {
        guard let steps = rows as? [Object], steps.allSatisfy({ (($0["beat"] as? NSNumber)?.doubleValue ?? -1) > t }) else {
          throw PlayerIssue("Use stem targets after at_beat.")
        }
        stems.insert(i)
      }
    }
    if !edits.isEmpty { draft = try draft.edited(edits) }
    for i in changed where draft.parts[i].start < beat {
      var lane = PassageAutomation(base.draft.parts[i],frames:scale)
      let v = lane.value(at:frame)
      var moves = draft.parts[i].moves ?? []
      let existing = moves.first { $0.beat == t }
      moves.removeAll { $0.beat == t }
      moves.append(.init(beat:t,gain:v.bands.w,low:v.bands.x,mid:v.bands.y,high:v.bands.z,
                         filter:v.filter,echo:v.sends.x,reverb:v.sends.y,
                         feedback:existing?.feedback,feedback_filter:existing?.feedback_filter))
      draft.parts[i].moves = moves.sorted { $0.beat < $1.beat }
    }
    for i in stems where draft.parts[i].start < beat {
      let old = base.draft.parts[i]
      var events = (old.stem_moves ?? []).filter { $0.beat < t }
      let targets = draft.parts[i].stem_moves ?? []
      for stem in StemLane.allCases {
        var lane = DeckStems.automation(old,stem:stem,frames:scale)
        let v = lane.value(at:frame)
        events.append(.init(stem:stem,beat:t,gain:v.bands.w,echo:v.sends.x,reverb:v.sends.y))
        if targets.isEmpty { events.append(.init(stem:stem,beat:t+1,gain:1,echo:0,reverb:0)) }
      }
      draft.parts[i].stem_moves = events+targets
      draft.parts[i].stem_set = old.stem_set
    }
    draft.parts += extra
    try draft.validate()
    guard base.leads == draft.leads else { throw PlayerIssue("Keep the lead order unchanged.") }
    return draft
  }

  init(base: DeckPassage, next: DeckPassage, beat: Int) throws {
    guard next.bpm == base.bpm, next.order == base.order, next.leads == base.leads,
          next.clips.count >= base.clips.count, beat > 0, beat <= base.draft.length, beat < next.draft.length else {
      throw PlayerIssue("Keep the tempo, anchors and lead order unchanged.")
    }
    for (a,b) in zip(base.clips,next.clips) {
      guard a.source.url == b.source.url, a.part.deck == b.part.deck, a.cue == b.cue,
            abs(a.rate-b.rate) < 0.000001 else {
        throw PlayerIssue("Changing that length would shift the active grid. Try another end beat.")
      }
    }
    self.base = base.name
    frame = Int((Double(beat)*next.beat*MixDeck.hz).rounded())
    replacement = try PassagePlayer(next)
  }
}

extension PassageStudio {
  func revise(_ args: Object, dj: DJTurn, library: Catalog, active: [String:Song],
              known: (String)->Bool) async throws -> String {
    guard let control = dj.deckControl, let id = args["passage"] as? String,
          let beat = args["at_beat"] as? Int, (1...767).contains(beat) else {
      throw PlayerIssue("Supply the rendering passage ID and a future whole beat.")
    }
    if let raw = args["exit_beats"] {
      guard let n = raw as? Int, (1...16).contains(n), args["edits"] == nil, args["add_parts"] == nil else {
        throw PlayerIssue("Use exit_beats alone to return to the current lead over 1–16 beats.")
      }
      return await control(.release(id,beat,n))
    }
    let snapshot = LiveSnapshot(id)
    let status = await control(.snapshot(snapshot))
    guard let base = snapshot.score else { return status }
    guard args["edits"] == nil || args["edits"] is [Object],
          args["add_parts"] == nil || args["add_parts"] is [Object] else { throw PlayerIssue("Use arrays of edits or layers.") }
    let rows = try await sampleRows(args["add_parts"] as? [Object] ?? [],library:library,active:active)
    let extra = rows.isEmpty ? [] : try PassageDraft.decode(rows).parts
    let draft = try LiveRevision.draft(base,beat:beat,edits:args["edits"] as? [Object] ?? [],extra:extra)
    var songs = [String:Song](), samples = pads
    for clip in base.clips {
      if let cut = clip.sample?.cut, cut.isInstrument {
        songs.merge(instrumentSources(cut,library:library,active:active),uniquingKeysWith:{ a,_ in a })
      } else {
        songs[clip.song.id] = active[clip.song.id] ?? clip.song
      }
      if let sample = clip.sample { samples[sample.cut.key] = sample }
    }
    for p in extra {
      if let key = p.sampler?.key, let cut = samples[key]?.cut, cut.isInstrument {
        songs.merge(instrumentSources(cut,library:library,active:active),uniquingKeysWith:{ a,_ in a })
        continue
      }
      guard p.sampler != nil || known(p.id) || sources.contains(p.id),
            let song = active[p.id] ?? library.byID[p.id] else { throw PlayerIssue("Use a supplied layer source.") }
      songs[p.id] = song
    }
    let key = "live-" + UUID().uuidString.prefix(10)
    let revision = try await Self.prepare {
      var next = try DeckPassage.resolve(String(key),draft,songs:songs,samples:samples,maintaining:base)
      next.chatCues = base.chatCues.filter { $0.beat < draft.length }
      return try LiveRevision(base:base,next:next,beat:beat)
    }
    try Task.checkCancellation()
    return await control(.revise(revision))
  }
}
