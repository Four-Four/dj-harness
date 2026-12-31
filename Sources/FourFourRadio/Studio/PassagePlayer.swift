import AVFoundation

// Rendering and score inspection share the same frame rounding, defaults and
// interpolation. Each reader advances its own cursor in chronological order.
struct PassageAutomation {
  struct Control {
    let frame: Int
    var bands: SIMD4<Float>   // low, mid, high, fader
    var filter: Float
    var sends = SIMD2<Float>.zero
  }
  private let keys: [Control]
  private var index = 0

  init(_ p: PassageDraft.Part, frames: Double) {
    let start = Int((Double(p.start)*frames).rounded())
    var keys: [Control]
    var current = Control(frame:start,bands:SIMD4(1,1,1,p.lead_beat == nil ? 0.35 : 1),filter:0)
    keys = [current]
    for m in p.moves ?? [] {
      let v = current.bands
      current = Control(frame:Int((m.beat*frames).rounded()),
        bands:SIMD4(m.low ?? v.x,m.mid ?? v.y,m.high ?? v.z,m.gain ?? v.w),
        filter:m.filter ?? current.filter,
        sends:SIMD2(m.echo ?? current.sends.x,m.reverb ?? current.sends.y))
      if current.frame == keys.last?.frame { keys.removeLast() }
      keys.append(current)
    }
    self.keys = keys
  }

  mutating func value(at frame: Int) -> Control {
    while index+1 < keys.count, keys[index+1].frame <= frame { index += 1 }
    let a = keys[index]
    var f = a.filter, v = a.bands, wet = a.sends
    if index+1 < keys.count {
      let b = keys[index+1]
      let t = Float(frame-a.frame)/Float(b.frame-a.frame)
      let smooth = t*t*(3-2*t)
      v += (b.bands-v)*smooth
      f += (b.filter-f)*smooth
      wet += (b.sends-wet)*smooth
    }
    return Control(frame:frame,bands:v,filter:f,sends:wet)
  }
}

// Each running instance is owned by a single producer, never by Core Audio.
// A rehearsal owns separate decoder, pitch lock, EQ and filter state.
final class PassagePlayer {
  private typealias Stereo = SIMD2<Float>
  private final class Voice {
    var monitored = true
    var probe = DeckProbe()
    var reaction: Reaction?
    let vocalOnly: Bool
    var drivesKeys = true
    var deck: MixDeck?
    var sequence: SampleSequence?
    let stems: DeckStems?
    var stemLevels: DeckStems.Levels?
    var stemDelay = Stereo.zero, stemRoom = Stereo.zero
    let start: Int
    let end: Int
    var extendedEnd: Int?
    let first: Bool
    let last: Bool
    let cycle: Double
    private var loop: [Stereo] = []
    private var automation: PassageAutomation
    private var eq = PerformanceEQ()
    private var filter = ChannelFilter()
    var effects: ChannelEffects?
    var sidechain: Sidechain?
    let openings: PhraseAnswer.Map?
    var gapIndex = 0
    let shared: Bool
    let channel: Int
    var dub: Stereo? { effects?.dub }
    var signal = Stereo.zero
    fileprivate var source = Stereo.zero
    var sends = Stereo.zero
    var peak: Float = 0
    var intervalPeak: Float = 0
    var blockPeak: Float = 0
    var bands = SIMD3<Float>(repeating: 1)
    var sweep: Float = 0
    var fader: Float = 0
    var vocalGain: Float = 1

    init(_ clip: DeckPassage.Clip, beat: Double, first: Bool, last: Bool) throws {
      self.first = first
      self.last = last
      let p = clip.part
      vocalOnly = p.stem == "vocals"
      reaction = p.response.map { Reaction($0,period:beat*MixDeck.hz) }
      let names = p.effects
      let echo = names.contains("echo"), reverb = names.contains("reverb")
      channel = p.deck
      shared = p.shared == true
      sidechain = p.duck.map(Sidechain.init)
      openings = clip.openings
      effects = !shared && (echo || reverb) ? ChannelEffects(echoBeats:p.echo_beats,feedback:p.feedback,decay:p.decay_seconds,
        echo:echo,reverb:reverb,beat:beat,
        moves:(p.moves ?? []).map { DubMove(beat:$0.beat,feedback:$0.feedback,feedback_filter:$0.feedback_filter) },
        start:Double(p.start)) : nil
      let frames = beat*MixDeck.hz
      start = Int((Double(p.start)*frames).rounded())
      end = Int((Double(p.end)*frames).rounded())
      cycle = Double(p.loop_beats ?? 0)*frames
      stems = clip.stemFiles == nil ? nil : try DeckStems(clip,frames:frames)
      stems?.responseLane = p.response?.lane
      if let sample = clip.sample, let pattern = p.sampler {
        sequence = try SampleSequence(sample,pattern:pattern,start:p.start,end:p.end,beat:beat)
      } else {
        sequence = nil
        let source = try MixDeck(clip.source)
        source.channel = p.deck
        try source.seek(clip.cue)
        source.speed = clip.rate
        // Sync still sets the cue and pitch-locked speed. For isolated
        // melodic stems choose splices by waveform similarity and real
        // attacks. Pinning every supposed kick can phase a sustained note.
        if p.sync != false && (p.stem == nil || p.stem == "drums") {
          source.beatLock = BeatLock(first:(clip.offset ?? 0)*MixDeck.hz/1000/clip.rate,period:frames)
        }
        deck = source
      }
      automation = PassageAutomation(p,frames:frames)
      if cycle > 0, let deck {
        let count = Int(cycle.rounded())
        let span = Double(p.loop_beats ?? 0)*beat*clip.rate
        deck.confineLoop(from:clip.cue,duration:span)
        stems?.beginLoop(count:count,from:clip.cue,duration:span)
        loop.reserveCapacity(count)
        for i in 0..<count {
          if i % 4096 == 0 { try Task.checkCancellation() }
          let (l,r) = try deck.sample()
          try stems?.cacheLoopFrame(deck.lastSplice)
          loop.append(.init(l,r))
        }
        LoopEdge.close(&loop)
        stems?.finishLoop()
      }
    }

    func inherit(_ old: Voice) {
      probe = old.probe
      if old.reaction?.rule == reaction?.rule { reaction = old.reaction }
      deck = old.deck
      sequence = old.sequence
      eq = old.eq
      filter = old.filter
      sidechain = old.sidechain
      if let previous = old.effects {
        if let effects { effects.inherit(previous) } else { effects = previous }
      }
      peak = old.peak
      intervalPeak = old.intervalPeak
    }

    func read(_ frame: Int, capture: Bool) throws {
      var raw: Stereo
      var loopPosition: Double?
      if let sequence {
        raw = sequence.sample(frame)
      } else if cycle > 0 {
        let phase = Double(frame-start)/cycle
        let pos = (phase-floor(phase))*Double(loop.count)
        loopPosition = pos
        let i = min(loop.count-1,Int(pos))
        raw = loop[i]+(loop[i+1 == loop.count ? 0 : i+1]-loop[i])*Float(pos-Double(i))
      } else if let deck {
        let (l,r) = try deck.sample()
        raw = .init(l,r)
      } else { throw PlayerIssue("Missing source for this part.") }
      let controls = automation.value(at:frame)
      var v = controls.bands
      if let openings { v.w *= openings.gain(frame,index:&gapIndex) }
      let f = controls.filter, wet = controls.sends
      source = raw
      let trim = reaction?.tick() ?? 1
      if let stems, let deck {
        stems.responseGain = trim
        stems.monitorVocal = frame % 8 == 0
        raw = try stems.mix(raw,frame:frame,cut:deck.lastSplice,loopPosition:loopPosition)
        stemDelay = stems.delay*v.w
        stemRoom = stems.room*v.w
        if capture { stemLevels = stems.levels }
      }
      if reaction?.rule.lane == nil {
        v.w *= trim
        stemDelay *= trim
        stemRoom *= trim
      }
      signal = filter.sample(eq.sample(raw,.init(v.x,v.y,v.z)),f,frame:frame)*v.w
      sends = wet
      if frame % 8 == 0 { vocalGain = v.w*(stems?.levels.gains.z ?? 1) }
      if capture {
        bands = SIMD3(v.x,v.y,v.z)
        sweep = f
        fader = v.w
      }
    }

    func finish(_ frame: Int, beat: Double, gain: Float) -> Stereo {
      let end = extendedEnd ?? self.end
      var x = signal * gain
      if let effects {
        if stems == nil { x = effects.sample(x,sends:sends,remaining:end-frame,at:beat) }
        else { x += effects.shared(x*sends.x+stemDelay*gain,x*sends.y+stemRoom*gain,remaining:end-frame,at:beat) }
      }
      // Five milliseconds of edge smoothing even for a hard mute. Preserve
      // continuity with the live lead on entry and the continuing one on exit.
      if frame-start < 240 {
        let edge = first ? source : .zero
        x = edge + (x-edge)*(Float(frame-start)/240)
      }
      if end-frame <= 240 {
        let edge = last ? source : .zero
        x = edge + (x-edge)*(Float(end-frame-1)/240)
      }
      blockPeak = max(blockPeak,abs(x.x),abs(x.y))
      return x
    }
  }

  let score: DeckPassage
  private(set) var delayMoves = [StudioMove]()
  var references = [PlaybackReference]()
  // Resolve instrument credits once. A block only gathers the active parts.
  let sourceIDs: [[String]]
  private let voices: [Voice]
  private let changes: [Int]
  private var bus: ChannelEffects?
  private var busPeak: Float = 0
  private var padPeak: Float = 0
  private let usesKeys: Bool
  private let responsive: Bool
  private var keys = Array(repeating:Stereo.zero,count:6)
  let total: Int
  private(set) var frame = 0
  private(set) var leadIndex = 0
  private var beatFrames: Double { score.beat*MixDeck.hz }
  // Score validation permits only full records as leads.
  var lead: MixDeck { voices[score.leads[leadIndex]].deck! }
  func includeFuturePlays(in origin: inout PassageOrigin) {
    for index in score.leads.dropFirst(leadIndex+1) {
      let deck = voices[index].deck!
      origin.plays[deck.song.id] = deck.playID
    }
  }
  var remaining: [Song] { score.leads.dropFirst(leadIndex+1).map { voices[$0].deck!.song } }
  var progress: Double { Double(frame)/beatFrames }
  var peaks: [Float] { voices.map(\.peak) }
  func readIntervalPeaks() -> [Float] {
    let result = voices.map(\.intervalPeak)
    for voice in voices { voice.intervalPeak = 0 }
    return result
  }
  var active: [Int] { voices.indices.filter { voices[$0].start <= frame && frame < voices[$0].end } }
  private(set) var revision: LiveRevision?
  // A part ending exactly at the join must not fade to silence and
  // immediately restart. Keep the event boundary but shift its tail ramp.
  func arm(_ edit: LiveRevision) throws {
    let next = edit.replacement
    let extended = voices.indices.filter { voices[$0].end == edit.frame && next.voices[$0].end > edit.frame }
    let wet = (bus != nil && total == edit.frame) || extended.contains { voices[$0].effects != nil }
    guard extended.isEmpty || edit.frame-frame >= (wet ? 3840 : 240) else {
      throw PlayerIssue("The ending fade has already begun. This part can no longer be extended.")
    }
    for i in extended { voices[i].extendedEnd = next.voices[i].end }
    revision = edit
  }
  private(set) var revisionAppliedAt: Int?
  private(set) var release: Range<Int>?
  var boundary: Int {
    min(changes.first { $0 > frame } ?? total,revision?.frame ?? total,release?.upperBound ?? total)
  }
  func endOnLead(_ name: String, beat: Int, length: Int) throws {
    guard name == score.name, revision == nil, release == nil, (1...16).contains(length),
          (1...score.draft.length).contains(beat), Double(beat) > progress,
          beat+length <= score.draft.length,
          !score.leads.dropFirst(leadIndex+1).contains(where: { (score.clips[$0].part.lead_beat ?? 0) <= beat+length }) else {
      throw PlayerIssue("Choose a future exit ending before the next lead change, within the passage.")
    }
    release = Int((Double(beat)*beatFrames).rounded())..<Int((Double(beat+length)*beatFrames).rounded())
  }

  func atRevision() -> PassagePlayer? {
    guard let revision, frame == revision.frame else { return nil }
    self.revision = nil
    let next = revision.replacement
    next.frame = frame
    next.revisionAppliedAt = frame
    next.delayMoves = delayMoves
    next.leadIndex = leadIndex
    for i in voices.indices {
      if voices[i].start < frame {
        next.voices[i].inherit(voices[i])
      } else if score.leads.contains(i), let deck = voices[i].deck {
        // Preserve queue identity even for a future lead.
        next.voices[i].deck = deck
      }
    }
    if let bus {
      if let target = next.bus { target.inherit(bus) } else { next.bus = bus }
    }
    return next
  }

  init(_ score: DeckPassage) throws {
    self.score = score
    sourceIDs = score.clips.map { $0.sample?.cut.trackIDs ?? [$0.song.id] }
    let scale = score.beat*MixDeck.hz
    total = Int((Double(score.draft.length)*scale).rounded())
    responsive = score.clips.contains { $0.part.response != nil }
    usesKeys = score.clips.contains { $0.part.duck != nil }
    let shared = score.clips.filter { $0.part.shared == true }
    let config = score.draft.bus
    bus = shared.isEmpty ? nil : ChannelEffects(echoBeats:config?.echo_beats,feedback:config?.feedback,
      decay:config?.decay_seconds,echo:shared.contains { $0.part.effects.contains("echo") },
      reverb:shared.contains { $0.part.effects.contains("reverb") },beat:score.beat,moves:config?.moves ?? [])
    voices = try score.clips.indices.map { i in
      try Task.checkCancellation()
      return try Voice(score.clips[i],beat:score.beat,first:i == score.leads.first,last:i == score.leads.last)
    }
    changes = Set(score.clips.flatMap { c in
      [c.part.start,c.part.end,c.part.lead_beat ?? 0].map { Int((Double($0)*scale).rounded()) }
    }).sorted()
  }

  // Called on the producer queue, between blocks. Never rewrite audio
  // already queued for an output device or replace the running delay line.
  func shape(_ change: DelayEdit) throws -> Double {
    try change.validate()
    guard score.name == change.passage, frame < total else { throw PlayerIssue("That passage is no longer rendering.") }
    let target: ChannelEffects?
    let end: Int
    if let number = change.part {
      guard voices.indices.contains(number-1), active.contains(number-1) else {
        throw PlayerIssue("Use an active part number, or omit part for the shared delay.")
      }
      let voice = voices[number-1]
      target = voice.effects
      end = voice.end
    } else {
      target = bus
      end = total
    }
    guard let target, target.dub != nil else { throw PlayerIssue("No delay on this return.") }
    guard progress + (change.beats ?? 0.25) <= Double(end)/beatFrames + 0.0001 else {
      throw PlayerIssue("The delay will end before this move finishes. Use a shorter ramp.")
    }
    target.shape(change,at:progress)
    delayMoves.append(StudioMove(frame:frame,change:change))
    return progress
  }

  func bind(_ playing: MixDeck, order: [Song]) {
    playing.channel = score.first.part.deck
    voices[score.leads[0]].deck = playing
    for (i,s) in zip(score.leads.dropFirst(),order.dropFirst()) { voices[i].deck?.updateSelection(s) }
  }

  // Split at control events so presentation receipts and history follow
  // the audible buffer even when the device is several seconds behind.
  func makeCapture(capacity: Int, lanes: [Int]) -> DeckCapture {
    var credits = [Int:[String]]()
    for lane in lanes { credits[voices[lane].channel,default:[]] += sourceIDs[lane] }
    return DeckCapture(frames:max(0,min(capacity,boundary-frame)),credits:credits,shared:bus != nil)
  }

  func render(_ buffer: AVAudioPCMBuffer, limit: Int = Int.max, review: AttackReview? = nil,
              capture: DeckCapture? = nil) throws {
    let count = min(Int(buffer.frameCapacity),boundary-frame,limit)
    guard count > 0, let dest = buffer.floatChannelData else { buffer.frameLength = 0; return }
    if let capture, count > capture.frames { throw PlayerIssue("Capture block too small.") }
    let lanes = active
    for lane in lanes { voices[lane].blockPeak = 0 }
    busPeak = 0
    padPeak = 0
    let scale = beatFrames
    let busEnd = revision?.frame == total ? revision?.replacement.total ?? total : total
    for i in 0..<count {
      var x = Stereo.zero, echo = Stereo.zero, room = Stereo.zero, pads = Stereo.zero
      let time = Double(frame)/scale
      if responsive && frame % 192 == 0 {
        for lane in lanes {
          let v = voices[lane]
          if let source = v.reaction?.rule.source {
            let other = lanes.first { voices[$0].channel == source && voices[$0].monitored }
            v.reaction?.check(v.probe,source:other.map { voices[$0].probe },beat:time)
          }
        }
      }
      if usesKeys {
        for ch in 1...5 { keys[ch] = .zero }
        for lane in lanes {
          let v = voices[lane]
          try v.read(frame,capture:i == 0)
          if v.drivesKeys { keys[v.channel] += v.signal }
        }
      }
      for lane in lanes {
        let v = voices[lane]
        if !v.monitored { continue }
        if !usesKeys { try v.read(frame,capture:i == 0) }
        let gain = v.sidechain.map { $0.follow(keys[$0.source]) } ?? 1
        let dry = v.finish(frame,beat:time,gain:gain)
        if frame % 8 == 0 {
          let vocal = v.vocalOnly ? v.source : v.stems?.vocal
          v.probe.sample(dry,vocal:vocal,frame:frame,period:scale,vocalGain:v.vocalGain*gain)
        }
        capture?.add(dry,deck:v.channel,frame:i)
        review?.layers?.add(dry,index:lane,frame:frame)
        if v.shared {
          echo += dry*v.sends.x + v.stemDelay*gain
          room += dry*v.sends.y + v.stemRoom*gain
        }
        if v.channel == 5 { pads += dry }
        else { review?.add(dry,channel:v.channel,frame:frame) }
        x += dry
      }
      review?.add(pads,channel:5,frame:frame)
      padPeak = max(padPeak,abs(pads.x),abs(pads.y))
      if let bus {
        let wet = bus.shared(echo,room,remaining:busEnd-frame,at:time)
        capture?.add(wet,deck:6,frame:i)
        x += wet
        busPeak = max(busPeak,abs(wet.x),abs(wet.y))
      }
      if let release, frame >= release.lowerBound {
        let u = Float(frame-release.lowerBound)/Float(release.count-1)
        let lead = voices[score.leads[leadIndex]], amount = u*u*(3-2*u)
        capture?.fadeToLead(deck:lead.channel,source:lead.source,amount:amount,frame:i)
        x += (lead.source-x)*amount
      }
      var l = x.x, r = x.y
      MixPerformance.limit(&l,&r)
      dest[0][i] = l*0.70
      dest[1][i] = r*0.70
      frame += 1
    }
    buffer.frameLength = UInt32(count)
    for lane in lanes {
      let voice = voices[lane]
      if let review { review.inspect(voice.probe.report(voice.channel,reacting:voice.reaction?.active == true,beat:progress),frame:frame-1) }
      voice.intervalPeak = max(voice.intervalPeak,voice.blockPeak)
      voice.peak = max(voice.peak,voice.blockPeak)
    }
    if leadIndex+1 < score.leads.count,
       let next = score.clips[score.leads[leadIndex+1]].part.lead_beat,
       frame >= Int((Double(next)*beatFrames).rounded()) { leadIndex += 1 }
    if frame >= total && revision == nil { lead.beatLock = nil }
  }

  // Identify parts at the beginning of this buffer, even when its final frame
  // advanced the lead. Keep one row per deck as it enters, leaves or is reused.
  func monitor(from start: Int, leader: Int) -> DeckMonitor {
    var rows = [DeckMonitor.Channel]()
    for deck in 1...5 {
      var selected: Int?
      for i in voices.indices where score.clips[i].part.deck == deck {
        let v = voices[i]
        if v.start <= start && start < v.end { selected = i; break }
        guard let j = selected else { selected = i; continue }
        let old = voices[j]
        if (old.end <= start && v.start > old.start) ||
           (old.start > start && v.start > start && v.start < old.start) { selected = i }
      }
      guard let selected else { continue }
      let activePads = deck == 5 ? voices.indices.filter {
        voices[$0].channel == 5 && voices[$0].start <= start && start < voices[$0].end
      }.sorted { voices[$0].blockPeak > voices[$1].blockPeak } : []
      func channel(_ i: Int) -> DeckMonitor.Channel {
        let clip = score.clips[i], p = clip.part, v = voices[i]
        let state: DeckMonitor.Channel.State = start < v.start
          ? .waiting(Double(v.start-start)/MixDeck.hz) : start >= v.end ? .finished : .playing
        let role: DeckMonitor.Channel.Role
        if let order = score.leads.firstIndex(of:i) {
          role = order == leader ? .lead : order > leader ? .incoming : .outgoing
        } else { role = .layer }
        var elapsed = Double(max(0,min(start,v.end)-v.start))
        var loopBeat: Int?
        if let beats = p.loop_beats {
          elapsed = elapsed.truncatingRemainder(dividingBy:v.cycle)
          loopBeat = 1 + min(beats-1,Int(elapsed/beatFrames))
        }
        return .init(id:deck,title:clip.song.title,artist:clip.song.artist,role:role,state:state,
          stem:p.stem,stemLevels:v.stemLevels,loop:p.loop_beats,loopBeat:loopBeat,seconds:v.sequence == nil ? clip.cue+elapsed*clip.rate/MixDeck.hz : clip.cue,
          bands:v.bands,filter:v.sweep,echo:v.sends.x,reverb:v.sends.y,gain:v.fader,peak:state == .playing ? v.blockPeak : 0,
          trigger:v.sidechain?.source,reduction:v.sidechain.map { -20*log10($0.gain) } ?? 0,
          dub:v.dub,shared:v.shared,padIndex:deck == 5 ? i : nil,rate:clip.rate,
          sample:v.sequence?.display(from:start,through:frame),answering:p.answer?.source,
          reading:v.probe.report(deck,reacting:v.reaction?.active == true,beat:progress))
      }
      var row = channel(activePads.first ?? selected)
      if activePads.count > 1 {
        row.otherPads = activePads.dropFirst().map(channel)
        row.summedPeak = padPeak
      }
      rows.append(row)
    }
    var result = DeckMonitor(channels:rows,name:voices.count == 1 ? "Solo" : "Layered mix",beat:Double(start)/beatFrames,
                             beats:score.draft.length,remaining:Double(total-start)/MixDeck.hz)
    result.busDub = bus?.dub
    result.busPeak = busPeak
    if leader+1 < score.leads.count {
      let next = score.clips[score.leads[leader+1]].part
      if let beat = next.lead_beat {
        result.nextLead = (next.deck, max(0,(Double(beat)*beatFrames-Double(start))/MixDeck.hz))
      }
    }
    return result
  }

  static func excerpt(_ score: DeckPassage, beat: Double, seconds: Int, review: AttackReview? = nil,
                      monitor: PartMonitor? = nil) throws -> AVAudioPCMBuffer {
    guard (0...Double(score.draft.length)).contains(beat), (1...12).contains(seconds) else {
      throw PlayerIssue("Check the starting beat and clip duration.")
    }
    let start = Int((beat*score.beat*MixDeck.hz).rounded()), count = Int(MixDeck.hz)*seconds
    let run = try PassagePlayer(score)
    if let monitor {
      for (i,voice) in run.voices.enumerated() where !monitor.includes(i) {
        voice.monitored = false
        voice.drivesKeys = monitor.solo
      }
    }
    guard start+count <= run.total,
          let format = AVAudioFormat(standardFormatWithSampleRate: MixDeck.hz,channels:2),
          let scratch = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4096),
          let result = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:UInt32(count)),
          let input = scratch.floatChannelData, let out = result.floatChannelData else {
      throw PlayerIssue("Choose a clip that ends inside the passage.")
    }
    while run.frame < start+count {
      try Task.checkCancellation()
      let pos = run.frame
      let inspect = pos + Int(scratch.frameCapacity) > start
      try run.render(scratch,limit:start+count-pos,review:inspect ? review : nil)
      let lo = max(pos,start)
      if run.frame > lo {
        for c in 0...1 {
          out[c].advanced(by:lo-start).update(from:input[c].advanced(by:lo-pos),count:run.frame-lo)
        }
      }
    }
    result.frameLength = result.frameCapacity
    return result
  }
}
