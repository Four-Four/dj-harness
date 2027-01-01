import Foundation
import AVFoundation
import RadioBackend

// Beat numbers are relative to the first source cue. Lead changes identify
// tracks for the queue and history. They do not move a fader.
struct PassageDraft: Codable, Sendable {
  struct Move: Codable, Sendable, Equatable {
    var beat: Double
    var gain: Float?
    var low: Float?
    var mid: Float?
    var high: Float?
    var filter: Float?
    var echo, reverb: Float?
    var feedback, feedback_filter: Float?
  }
  struct Part: Codable, Sendable, Equatable {
    var deck: Int
    var id: String
    var start: Int
    var end: Int
    var cue_seconds: Double
    var lead_beat: Int?
    var loop_beats: Int?
    var stem: String?
    var stem_set: String?
    var stem_moves: [StemMove]?
    var sync: Bool?
    var advance_ms: Double?
    var moves: [Move]?
    var echo_beats: Double?
    var feedback, decay_seconds: Float?
    var sampler: SamplePattern?
    var duck: Duck?
    var answer: PhraseAnswer?
    var shared: Bool?
    var response: LocalResponse?

    var effects: [String] {
      let keys = moves ?? []
      var names = [String]()
      if keys.contains(where: { ($0.filter ?? 0) != 0 }) { names.append("filter") }
      if (keys.contains { ($0.echo ?? 0) > 0 } || stem_moves?.contains { ($0.echo ?? 0) > 0 } == true) { names.append("echo") }
      if (keys.contains { ($0.reverb ?? 0) > 0 } || stem_moves?.contains { ($0.reverb ?? 0) > 0 } == true) { names.append("reverb") }
      if duck != nil { names.append("duck") }
      if answer != nil { names.append("answer") }
      return names
    }
  }
  var parts: [Part]
  var bus: SharedFX?

  static func decode(_ rows: [Object]) throws -> Self {
    guard (1...24).contains(rows.count) else { throw PlayerIssue("Supply 1–24 parts.") }
    do {
      let data = try JSONSerialization.data(withJSONObject: rows)
      return Self(parts: try JSONDecoder().decode([Part].self, from: data))
    } catch { throw PlayerIssue("Check part IDs, deck numbers, source seconds and beat numbers.") }
  }
  var length: Int { parts.map(\.end).max() ?? 0 }
  var leads: [Int] {
    parts.indices.filter { parts[$0].lead_beat != nil }
      .sorted { parts[$0].lead_beat! < parts[$1].lead_beat! }
  }
  func missingStems(_ songs:[String:Song]) throws -> Bool {
    for p in parts where p.sampler == nil && (p.stem != nil || p.stem_moves?.isEmpty == false) {
      guard let song = songs[p.id] else { throw PlayerIssue("Unknown stem source.") }
      let files: [String:URL]
      if let key = p.stem_set, key != "original" {
        guard let cached = try? StemSet.open(key,song.url) else { return true }
        files = cached.files
      } else if p.stem_set == nil, let best = StemSet.best(song.url) { files = best.files }
      else { files = StemSeparationService.radioStems(for:song.url) }
      let needed = p.stem.map { [$0] } ?? StemLane.allCases.map(\.rawValue)
      if !needed.allSatisfy({ files[$0] != nil }) { return true }
    }
    return false
  }

  func validate() throws {
    guard (1...24).contains(parts.count), (1...768).contains(length),
          let first = leads.first, let last = leads.last,
          parts[first].lead_beat == 0, parts[first].start == 0,
          parts[first].advance_ms ?? 0 == 0, parts[last].end == length,
          Set(leads.map { parts[$0].id }).count == leads.count
    else { throw PlayerIssue("Begin with one full track leading at beat 0. Keep the last lead running to the end. Use each lead ID once.") }
    try bus?.validate(length:length)
    for (i,p) in parts.enumerated() {
      guard p.sampler == nil ? (1...4).contains(p.deck) : p.deck == 5 else {
        throw PlayerIssue("Use decks 1–4 for recordings and stems. Only sampler parts use channel 5.")
      }
      guard p.start >= 0, p.end > p.start,
            (0...86400).contains(p.cue_seconds), (-50...50).contains(p.advance_ms ?? 0),
            p.deck == 5 || !parts[..<i].contains(where: { $0.deck == p.deck && $0.start < p.end && p.start < $0.end })
      else { throw PlayerIssue("Check deck \(p.deck) for overlapping parts or invalid cues.") }
      if p.stem_set != nil && p.stem == nil && p.stem_moves?.isEmpty != false {
        throw PlayerIssue("Pair stem_set with a stem or stem_moves.")
      }
      try StemMove.validate(p)
      try p.response?.validate(p, all:parts)
      if let duck = p.duck {
        try duck.validate(available:Set(parts.filter {
          $0.deck != p.deck && $0.start < p.end && p.start < $0.end
        }.map(\.deck)))
      }
      if p.shared == true && (p.echo_beats != nil || p.feedback != nil || p.decay_seconds != nil ||
          (p.moves ?? []).contains(where: { $0.feedback != nil || $0.feedback_filter != nil })) {
        throw PlayerIssue("Put shared delay and room settings and feedback moves on bus. Set echo and reverb sends on the parts.")
      }
      if let pattern = p.sampler {
        guard parts.filter({$0.deck == 5 && $0.start <= p.start && p.start < $0.end}).count <= 4 else {
          throw PlayerIssue("Up to four sample parts can sound at once on channel 5.")
        }
        guard p.lead_beat == nil, p.loop_beats == nil, p.sync == nil, p.advance_ms == nil else {
          throw PlayerIssue("A sampler plays on channel 5. Omit lead_beat, loop_beats, sync and advance_ms.")
        }
        try pattern.validate(length:p.end-p.start)
      }
      if let lead = p.lead_beat {
        guard (p.start..<p.end).contains(lead), p.loop_beats == nil, p.stem == nil, p.sync != false
        else { throw PlayerIssue("Use a synced, unlooped full track as lead. Use stem_moves on the lead. Put a loop or single isolated stem on another deck.") }
      }
      if let n = p.loop_beats, !(1...64).contains(n) || n > p.end-p.start {
        throw PlayerIssue("Fit at least one complete 1–64 beat loop inside its part.")
      }
      try TransitionFX.validate(p.echo_beats,p.feedback,p.decay_seconds)
      let moves = p.moves ?? []
      guard moves.count <= 32 else { throw PlayerIssue("Use up to 32 moves per part.") }
      var previous = -1.0
      for m in moves {
        guard (Double(p.start)...Double(p.end)).contains(m.beat), m.beat > previous,
              (-1...1).contains(m.filter ?? 0), (-1...1).contains(m.feedback_filter ?? 0),
              (0...0.94).contains(m.feedback ?? 0),
              [m.gain,m.low,m.mid,m.high,m.echo,m.reverb].allSatisfy({ (0...1).contains($0 ?? 1) })
        else { throw PlayerIssue("Order the moves inside each part. Use gain, EQ, echo and reverb 0–1, filter −1 to 1.") }
        previous = m.beat
      }
    }
    for (a,b) in zip(leads,leads.dropFirst()) {
      guard parts[a].lead_beat! < parts[b].lead_beat!, parts[a].end >= parts[b].lead_beat! else {
        throw PlayerIssue("Each lead must last until the next lead starts.")
      }
    }
  }
}

struct DeckPassage: Sendable {
  struct Clip: Sendable {
    var part: PassageDraft.Part
    var openings: PhraseAnswer.Map?
    let song: Song
    let source: Song
    let cue: Double
    let rate: Double
    let offset: Double?
    let duration: Double
    var sample: RadioSample?
    var stemFiles: [String:URL]?
    var stemHold, answerHold: StemCache.Hold?
    var info: Object {
      var row: Object = ["deck":part.deck, "id":song.id, "cue_seconds":cue, "rate":rate,
                         "start":part.start,"end":part.end,"source":part.stem ?? "full"]
      row["lead_beat"] = part.lead_beat
      row["loop_beats"] = part.loop_beats
      row["attack_ms"] = offset
      if let sample, let sequence = part.sampler {
        if sample.cut.isInstrument {
          row["id"] = nil
          row["source"] = sample.cut.loop == nil ? "patch" : "pattern"
        }
        var pad = sample.cut.info
        pad["hits"] = sample.rhythm?.attacks.count ?? sequence.steps.count
        pad["repeat_beats"] = sequence.repeat_beats
        pad["swing"] = sample.cut.loop?.swing ?? sequence.swing
        row["sampler"] = pad
      }
      if let rule = part.response { row["response"] = try? JSONSerialization.jsonObject(with:JSONEncoder().encode(rule)) }
      row["stem_set"] = part.stem_set
      if let moves = part.stem_moves, !moves.isEmpty {
        row["stem_moves"] = try? JSONSerialization.jsonObject(with:JSONEncoder().encode(moves))
      }
      row["duck"] = part.duck?.object
      if let openings, let answer = part.answer {
        var gaps = openings.summary
        gaps["source"] = answer.source
        row["answer"] = gaps
      }
      row["shared"] = part.shared
      if !part.effects.isEmpty { row["effects"] = part.effects }
      return row
    }
  }
  let name: String
  let draft: PassageDraft
  let clips: [Clip]
  let leads: [Int]
  let bpm: Double
  let continuation: PassageStart
  var rhythmChecks = [RhythmCheck]()
  var fallbackFor: String?
  var revisit: StemWatch?
  var replaces: String?
  var chatCues: [MixChat.Cue] = []
  var beat: Double { 60/bpm }
  var first: Clip { clips[leads[0]] }
  var order: [String] { leads.map { clips[$0].song.id } }
  var summary: String { name + " · " + leads.map { clips[$0].song.title }.joined(separator:" → ") }
  var metadata: Object {
    var data: Object = ["passage":name,"bpm":bpm,"lead_order":order,"beats":draft.length,
     "seconds":Double(draft.length)*beat,"next_start":continuation.info(),"parts":clips.map(\.info),"chat_beats":chatCues.map(\.beat)]
    if !rhythmChecks.isEmpty { data["rhythm_checks"] = rhythmChecks.map(\.info) }
    data["revisit_stems"] = revisit?.ids
    data["replaces"] = replaces
    return data
  }

  /// Use the same tolerance for a stem search and the actual score. Test
  /// intermediate beats as well as the average tempo of the whole window.
  static func fitsSync(_ grid: [Beat], from j: Int, count: Int, rate: Double, beat: Double) -> Bool {
    guard (0.94...1.06).contains(rate), grid.indices.contains(j), count >= 0, count < grid.count-j else { return false }
    let cue = grid[j].time
    return (0...count).allSatisfy { abs(grid[j+$0].time-cue-Double($0)*rate*beat) <= 0.025 }
  }

  // Resolve the physical cues before accepting a score. No analysis, model
  // calls, or stem discovery can run on the output queue.
  static func resolve(_ name: String, _ draft: PassageDraft, songs: [String:Song],
                      samples: [String:RadioSample] = [:], maintaining: DeckPassage? = nil,
                      stems: (URL) -> [String:URL] = { StemSeparationService.radioStems(for:$0) }) throws -> Self {
    try draft.validate()
    var draft = draft
    let leads = draft.leads
    let root = draft.parts[leads[0]]
    guard let song = songs[root.id] else { throw PlayerIssue("Unknown lead track.") }
    let anchor = try MixDeck(song)
    func closest(_ deck: MixDeck, _ cue: Double) -> Int? {
      let i = deck.beats.indices.min { abs(deck.beats[$0].time-cue) < abs(deck.beats[$1].time-cue) }
      if let i, abs(deck.beats[i].time-cue) < 0.85 { return i }
      return nil
    }
    guard let i = closest(anchor,root.cue_seconds), (40...300).contains(anchor.beats[i].bpm) else {
      throw PlayerIssue("Choose an anchor cue near a known beat.")
    }
    let bpm = anchor.beats[i].bpm, beat = 60/bpm
    guard Double(draft.length)*beat <= 360 else { throw PlayerIssue("Use a passage of at most six minutes.") }
    var continuation: PassageStart?
    var prepared = samples
    var pieces = [Int:Clip](), baseAttack = 0.0, loopSeconds = 0.0
    for k in [leads[0]] + draft.parts.indices.filter({$0 != leads[0]}) {
      try Task.checkCancellation()
      var p = draft.parts[k]
      if let pattern = p.sampler {
        guard var sample = prepared[pattern.key], sample.cut.id == p.id, sample.cut.stem == p.stem, sample.cut.stem_set == p.stem_set,
              sample.cut.start_seconds == p.cue_seconds else {
          throw PlayerIssue("Unknown or changed sample. Check sample_bank and use its key.")
        }
        try sample.cut.patch?.checkSteps(pattern)
        if let loop = sample.cut.loop {
          try loop.checkSources(songs,requireAll:true)
          // Place the original attacks on the actual lead grid, including on
          // recall. The one-shot pitch stays independent of the preview tempo.
          if loop.bpm != bpm {
            sample = try RadioSample.instrument(sample.cut,songs:songs,bpm:bpm)
            prepared[pattern.key] = sample
          }
        }
        let song: Song
        if sample.cut.isInstrument {
          song = Song(id:p.id,title:sample.cut.title,artist:sample.cut.artist,duration:sample.cut.seconds,
                      url:URL(string:"djharness:instrument")!)
        } else if let recording = songs[p.id] { song = recording }
        else { throw PlayerIssue("Missing sample source.") }
        _ = try pattern.stretches(sourceFrames:sample.frames.count,beat:beat)
        var display = song
        if sample.cut.masterIDs != nil {
          display.title = sample.cut.title
          display.artist = sample.cut.artist
        }
        pieces[k] = Clip(part:p,song:display,source:song,cue:p.cue_seconds,rate:1,offset:nil,
                         duration:sample.duration,sample:sample)
        continue
      }
      guard let song = songs[p.id] else { throw PlayerIssue("Choose supplied library IDs.") }
      var source = song
      // Freeze the resolved version on the score. A completed background
      // upgrade must never change an audition when it is edited or scheduled.
      var selected: StemSet.Cached?
      if p.stem != nil || p.stem_moves?.isEmpty == false {
        if let key = p.stem_set {
          selected = key == "original" ? nil : try StemSet.open(key,song.url)
        } else {
          selected = StemSet.best(song.url)
          p.stem_set = selected?.spec.key ?? "original"
          draft.parts[k] = p
        }
      }
      let hold = try selected?.hold()
      if let stem = p.stem {
        guard let url = (selected?.files ?? stems(song.url))[stem] else {
          throw PlayerIssue("No cached \(stem) for deck \(p.deck). Check available sources.")
        }
        source.url = url
      }
      let deck = k == leads[0] ? anchor : try MixDeck(source)
      if p.stem != nil { try RadioSample.checkAlignment(deck.duration,with:song.url) }
      let count = p.loop_beats ?? (p.end-p.start)
      let seconds = Double(count)*beat
      var cue = p.cue_seconds, rate = 1.0
      var attack: Double?
      // A future edit must not recalculate the attack correction or tempo
      // of a decoder that will continue across the join. Extending a part
      // can change the average of a millisecond-rounded grid.
      let pinned = maintaining.flatMap { $0.clips.indices.contains(k) ? $0.clips[k] : nil }
      if let pinned {
        guard pinned.source.url == source.url, pinned.part.start == p.start,
              pinned.part.cue_seconds == p.cue_seconds, pinned.part.advance_ms == p.advance_ms else {
          throw PlayerIssue("Source or cue changed during revision.")
        }
      }
      if p.sync != false {
        guard let j = closest(deck,cue), deck.beats[j].bpm > 0 else {
          throw PlayerIssue("Deck \(p.deck) needs a beat near its cue. An unsynced texture can use sync false.")
        }
        let grid = deck.beats
        cue = grid[j].time
        let period = 60/grid[j].bpm
        let n = min(count,grid.count-j-1)
        let span = n == count ? grid[j+n].time-cue : Double(count)*period
        rate = pinned?.rate ?? span/seconds
        guard fitsSync(grid,from:j,count:n,rate:rate,beat:beat) else {
          throw PlayerIssue("Deck \(p.deck) is outside ±6% or drifts over 25 ms. Try a different cue, shorter part or a free texture.")
        }
        if k == leads[0] {
          // No rate discontinuity when entering from ordinary playback.
          guard abs(span-seconds) < 0.025 else { throw PlayerIssue("Anchor tempo changes. Shorten this passage.") }
          rate = 1
        }
        if let pinned { attack = pinned.offset }
        else {
          let times = grid[j..<min(j+min(count,16),grid.count)].map(\.time)
          // Isolated notes can be deliberately behind the beat. Apply the
          // recording's attack correction consistently across its stems.
          if times.count >= 4, let reader = try? BeatTiming(song.url) {
            attack = try reader.measure(times).offsetMS
          }
        }
        if k == leads[0] { baseAttack = attack ?? 0 }
        else if let attack, abs(attack-baseAttack*rate) <= 45 {
          cue += (attack-baseAttack*rate)/1000
        }
      }
      cue += (p.advance_ms ?? 0)*rate/1000
      if let pinned { cue = pinned.cue }
      if cue < 0 && cue > -0.05 { cue = 0 }
      let end = cue + seconds*rate
      try selected?.spec.check(cue,end)
      guard cue >= 0, end + (p.loop_beats == nil ? 0.001 : 0.015) < deck.duration else {
        throw PlayerIssue("Deck \(p.deck) exceeds its recording. Choose an earlier cue, shorter part or loop.")
      }
      if p.loop_beats != nil { loopSeconds += seconds }
      var clip = Clip(part:p,song:song,source:source,cue:cue,rate:rate,offset:attack,duration:deck.duration)
      clip.stemHold = hold
      if p.stem_moves?.isEmpty == false {
        let files = selected?.files ?? stems(song.url)
        guard StemLane.allCases.allSatisfy({ files[$0.rawValue] != nil }) else {
          throw PlayerIssue("Deck \(p.deck) needs all four stems. Check request_stems or omit stem_moves.")
        }
        clip.stemFiles = files
      }
      pieces[k] = clip
      if k == leads.last {
        let frames = beat * MixDeck.hz
        let played = (Double(p.end)*frames).rounded() - (Double(p.start)*frames).rounded()
        continuation = PassageStart(deck, at:cue + played*rate/MixDeck.hz, rate:rate)
      }
    }
    guard loopSeconds <= 120 else { throw PlayerIssue("Use up to 120 seconds of loop sources before repeats.") }
    guard let continuation else { throw PlayerIssue("Missing final lead.") }
    var resolved = draft.parts.indices.map { pieces[$0]! }
    try Self(name:name,draft:draft,clips:resolved,leads:leads,bpm:bpm,continuation:continuation).checkDirections(songs)
    try PhraseAnswer.prepare(&resolved,draft:&draft,beat:beat,stems:stems)
    var score = Self(name:name,draft:draft,clips:resolved,leads:leads,bpm:bpm,continuation:continuation)
    if maintaining == nil { score.rhythmChecks = try score.inspectRhythm() }
    return score
  }

  func checkDirections(_ songs: [String:Song]) throws {
    for (i,c) in clips.enumerated() {
      if let cut = c.sample?.cut, cut.isInstrument {
        try cut.loop?.checkSources(songs,requireAll:false)
        continue
      }
      // Master offsets refer to presented output, never to a library file.
      if c.sample?.cut.masterIDs != nil { continue }
      let intent = (songs[c.song.id] ?? c.song).mixIntent
      let span = c.sample?.cut.seconds ?? (Double(c.part.loop_beats ?? (c.part.end-c.part.start))*beat*c.rate)
      let end = c.cue + span
      func conflict(_ reason: String) -> PlayerIssue {
        let range = String(format:"%.3f–%.3fs",c.cue,end)
        return PlayerIssue("\(name) part \(i+1) on deck \(c.part.deck), \(c.song.id) at \(range). \(reason)")
      }
      if let interval = intent.protected.first(where:{ $0.overlaps(c.cue..<end) }) {
        throw conflict(String(format:"Keep this part outside protect %.3f–%.3fs.",interval.lowerBound,interval.upperBound))
      }
      // An arrangement that returns to its only lead is not an exit.
      // Its layers must still respect every protected interval.
      if i == leads.first, leads.count > 1, c.cue + PassageStart.tolerance < intent.earliestExit {
        let field = intent.earliestExit == intent.playThrough ? "play_through" : "protect"
        throw conflict(String(format:"Start this exit at or after %.3fs (%@).",intent.earliestExit,field))
      }
      if let entry = intent.enterAfter, c.cue + PassageStart.tolerance < entry {
        throw conflict(String(format:"Move the cue to enter_after %.3fs or later.",entry))
      }
      if let limit = intent.exitBefore, end > limit + PassageStart.tolerance {
        throw conflict(String(format:"Finish by exit_before %.3fs. Shorten the part or move it earlier.",limit))
      }
    }
  }
}
