import AVFoundation
import RadioBackend

struct Beat: Equatable {
  let time: Double
  let bpm: Double
  let downbeat: Bool
}

enum BeatAnalysis {
  static func grid(for song: Song) -> [Beat] {
    if !song.tempoMarks.isEmpty { return exportedGrid(song) }
    guard let url = song.analysis,
      let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      size < 8_000_000, let data = try? Data(contentsOf: url)
    else { return [] }
    return read(data)
  }

  // Rekordbox ANLZ DAT, PQTZ entries are big-endian: beat in bar, BPM x100, milliseconds.
  static func read(_ data: Data) -> [Beat] {
    guard data.count >= 28, data.starts(with: "PMAI".utf8) else { return [] }
    func number(_ i: Int, _ n: Int) -> Int { data[i..<i + n].reduce(0) { $0 << 8 | Int($1) } }
    var p = number(4, 4)
    while p >= 12, p + 12 <= data.count {
      let header = number(p + 4, 4)
      let size = number(p + 8, 4)
      guard header >= 12, size >= header, p + size <= data.count else { break }
      if data[p..<p + 4].elementsEqual("PQTZ".utf8), header >= 24 {
        let count = number(p + 20, 4)
        guard count > 1, count <= (size - header) / 8 else { return [] }
        var beats: [Beat] = []
        for i in 0..<count {
          let j = p + header + i * 8
          let t = Double(number(j + 4, 4)) / 1000
          let bpm = Double(number(j + 2, 2)) / 100
          guard (20...400).contains(bpm), t > (beats.last?.time ?? -1) else { return [] }
          beats.append(Beat(time: t, bpm: bpm, downbeat: number(j, 2) == 1))
        }
        return beats
      }
      p += size
    }
    return []
  }

  // Estimate the local pulse at each end independently. Weak evidence uses a short handover.
  static func pulse(_ file: PCMReader, at start: Double, hint: Double?) throws -> [Beat] {
    let hz = file.processingFormat.sampleRate
    let hop = max(1, Int(hz / 100))
    let first = AVAudioFramePosition(start * hz)
    let length = min(Int(file.length - first), hop * 1800)
    guard length > hop * 250,
      let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(length))
    else { return [] }
    try file.read(from: first, into: buffer)
    guard let x = buffer.floatChannelData?[0] else { return [] }
    var hits: [Double] = []
    var previous = 0.0
    var low = 0.0
    let alpha = 1 - exp(-2 * .pi * 160 / hz)
    for i in 0..<(Int(buffer.frameLength) / hop) {
      var power = 0.0
      for j in 0..<hop {
        low += alpha * (Double(x[i * hop + j]) - low)
        power += abs(low)
      }
      let energy = log1p(power)
      hits.append(max(0, energy - previous))
      previous = energy
    }
    guard hits.count > 220 else { return [] }
    let hzEnv = hz / Double(hop)
    var best = 0.0
    var period = 0.0
    var phase = 0.0
    let total = hits.reduce(0, +)
    guard total > 1 else { return [] }
    let suggested = hint.flatMap { (45...210).contains($0) ? $0 : nil }
    let tempos = suggested.map { [$0] } ?? Array(stride(from: 65.0, through: 180.0, by: 0.5))
    for bpm in tempos {
      let n = hzEnv * 60 / bpm
      var bins = [Double](repeating: 0, count: Int(n.rounded()))
      for (i, h) in hits.enumerated() {
        let fraction = (Double(i) / n).truncatingRemainder(dividingBy: 1)
        bins[min(bins.count - 1, Int(fraction * Double(bins.count)))] += h
      }
      for k in bins.indices {
        let score =
          (bins[k] + bins[(k + 1) % bins.count] + bins[(k + bins.count - 1) % bins.count]) / total
        if score > best {
          best = score
          period = 60 / bpm
          phase = Double(k) * period / Double(bins.count)
        }
      }
    }
    guard best > 0.22 else { return [] }
    return (0..<Int(Double(length) / hz / period)).map {
      Beat(time: start + phase + Double($0) * period, bpm: 60 / period, downbeat: false)
    }
  }
}

// File I/O and mixing run on a producer queue. Core Audio only consumes ready PCM.
// Both decks advance on the same output sample clock.
final class MixDeck {
  let playID: UUID
  var channel = 1
  static let hz = 48_000.0
  private(set) var song: Song
  func updateSelection(_ selection: Song) {
    guard selection.id == song.id else { return }
    song.handover = selection.handover
    song.djNote = selection.djNote
    song.mixIntent = selection.mixIntent
  }
  func updateIntent(_ intent: MixIntent) { song.mixIntent = intent }

  func startAtRequestedEntry() throws {
    guard let entry = song.mixIntent.enterAfter, entry > 0, entry <= duration - 1 else { return }
    try seek(entry)
  }
  // Reopening the same play on launch keeps its existing History entry.
  var reportedPlayback = false
  let file: PCMReader
  private let pages: StereoPages
  let beats: [Beat]
  var cachedTiming: BeatEvidence?
  let preparation: RadioTrackPreparation
  let duration: Double
  let sampleRate: Double
  let length: Int64
  private let stretch = TimeStretch()
  var beatLock: BeatLock?
  private var cursor = 0.0
  var speed = 1.0
  static let recoveryStep = 0.018 / hz

  // Source distance until the first frame at normal speed. render samples
  // before incrementing speed, so include the initial rate, not the final 1.
  static func recoveryDistance(_ rate: Double) -> Double {
    let n = (abs(rate-1)/recoveryStep).rounded(.up)
    let delta = rate > 1 ? -recoveryStep : recoveryStep
    return n*(rate + (n-1)*delta/2)/hz
  }

  var position: Double { cursor / sampleRate }
  var remaining: Double { max(0, duration - position) / speed }
  var playbackBPM: Double? {
    // A rekordbox grid can change tempo within a track. Use the beat at the playhead.
    var first = 0
    var end = beats.count
    while first < end {
      let middle = first + (end - first) / 2
      if beats[middle].time <= position { first = middle + 1 } else { end = middle }
    }
    let bpm = beats.isEmpty ? song.bpm : beats[max(0, first - 1)].bpm
    guard let bpm, bpm.isFinite, bpm > 0 else { return nil }
    return bpm * speed
  }

  init(_ song: Song, playID: UUID = UUID()) throws {
    self.song = song
    self.playID = playID
    file = try PCMReader(song.url)
    let format = file.processingFormat
    sampleRate = format.sampleRate
    length = file.length
    duration = Double(length) / sampleRate
    pages = try StereoPages(file)
    var grid = BeatAnalysis.grid(for: song)
    if grid.isEmpty {
      grid = try BeatAnalysis.pulse(file, at: 0, hint: song.bpm)
      if duration > 37 { grid += try BeatAnalysis.pulse(file, at: duration - 18, hint: song.bpm) }
    }
    beats = grid
    cachedTiming = BeatTiming.cached(TimingSource(song,beats:grid,duration:duration))
    preparation = RadioTrackPreparation(RadioPlacementInput(song: song, duration: duration, beats: grid))
    try seek(0)
  }
  func seek(_ seconds: Double) throws {
    guard seconds.isFinite else { throw PlayerIssue("Invalid track position.") }
    let target = max(0, min(Double(length - 1), seconds * sampleRate))
    try pages.loadPage(containing: Int64(target))
    cursor = target
    stretch.reset()
    beatLock = nil
  }
  func confineLoop(from cue: Double, duration: Double) {
    pages.confineLoop(from:cue,duration:duration)
  }
  // All components of a record follow the splice chosen by the full mix.
  // Read after sample() on the same producer, before changing the rate.
  var lastSplice: TimeStretch.Splice {
    if speed != 1 || stretch.active { return stretch.lastSplice }
    return .init(head:position-1/Self.hz)
  }
  func sample() throws -> (Float, Float) {
    guard cursor < Double(length) else { return (0, 0) }
    let sourceStep = sampleRate / Self.hz
    let value: SIMD2<Float>
    if speed != 1 || stretch.active {
      value = try stretch.sample(at: cursor, sourceStep: sourceStep, rate: speed, beatLock: beatLock, read: pages.source(at:))
    } else {
      value = try pages.source(at: cursor)
    }
    cursor += sourceStep * speed
    return (value.x, value.y)
  }
}

enum RadioHandover: String, Codable, Sendable {
  case automatic, cut, fade

  var lead: Double {
    switch self {
    case .automatic: 12
    case .cut: 0.015
    case .fade: 1.5
    }
  }
}

struct Overlap: Sendable {
  let delay: Double
  var entry: Double
  let rate: Double
  let seconds: Double
  let matched: Bool
  var style: RadioHandover = .automatic
  // Fractions of the overlap. Outgoing bass clears before incoming bass returns.
  var bassOut = 0.5
  var bassIn = 0.75
  var beats = 0
  var beatLock: BeatLock?
  var arrangement: MixArrangement = .blend
  var loop: LoopLayer?
  var fx: [TransitionFX] = []

  // The automatic pair consumes its last incoming sample at t == 1.
  // Reserve enough source for that sample and the full recovery ramp.
  var readyPosition: Double {
    guard style == .automatic else { return entry }
    let frames = ceil(seconds*MixDeck.hz)+1
    return entry + frames*rate/MixDeck.hz + MixDeck.recoveryDistance(rate)
  }
  func releases(by cue: Double?) -> Bool {
    guard let cue else { return true }
    return readyPosition <= cue + (style == .automatic ? PassageStart.tolerance : 0)
  }

  static func plan(from out: MixDeck, to inc: MixDeck, prompt: Bool = false,
                   window: RadioMixPlacement.Window = .init()) -> Self {
    plan(from: TimingSource(out), to: TimingSource(inc), position: out.position, speed: out.speed,
         prompt: prompt, window: window)
  }
  static func plan(from out: TimingSource, to inc: TimingSource, position: Double, speed: Double = 1,
                   prompt: Bool = false, window: RadioMixPlacement.Window = .init()) -> Self {
    let style = inc.song.handover
    let entry = window.earliestEntry <= inc.duration - 1 ? window.earliestEntry : 0
    let left = min((out.duration - position) / speed, max(0, (window.latestFinish - position) / speed))
    let arrival = min(inc.duration, window.latestArrival)
    if style != .automatic {
      return .init(delay: 0, entry: entry, rate: 1, seconds: max(0.001, min(left, style.lead)),
                   matched: false, style: style)
    }
    let upcoming = out.beats.drop(while: { $0.time < position })
    let near = upcoming.prefix(while: { $0.time - position < min(2.5, left / 3) })
    let candidates = inc.beats.drop(while: { $0.time < entry }).prefix(while: { $0.time < entry + 6 })
    if let a = prompt ? near.first : (near.first(where: \.downbeat) ?? near.first),
      let b = candidates.first(where: \.downbeat) ?? candidates.first, b.time < arrival
    {
      let ratio = a.bpm * speed / b.bpm
      let delay = (a.time - position) / speed
      let beat = 60 / (a.bpm * speed)
      let available = min(left - delay, (arrival - b.time) / ratio)
      let bars = floor(min(4, available / (4 * beat)))
      if (0.94...1.06).contains(ratio), bars > 0 {
        return .init(
          delay: delay, entry: b.time, rate: ratio, seconds: bars * 4 * beat, matched: true, beats: Int(bars)*4)
      }
    }
    if arrival - entry < 0.25 || left < 0.25 {
      return .init(delay: 0, entry: entry, rate: 1, seconds: max(0.001, min(left, RadioHandover.cut.lead)),
                   matched: false, style: .cut)
    }
    return .init(
      delay: 0, entry: entry, rate: 1, seconds: min(2.5, left, arrival - entry, (inc.duration - entry) / 2),
      matched: false)
  }
}

/// A resolved handover at normal outgoing speed. The audition and the player
/// share the same source cues, rate and gain automation.
struct ScheduledMix: Sendable {
  var exit: Double
  var timing: TimingReport?
  var overlap: Overlap
  let bars: Int?
  var entry: Double { overlap.entry }
  var status: MixPointStatus {
    if let bars { return .ready(exit: exit, entry: entry, bars: bars) }
    return .bounded(exit: exit, entry: entry, late: false)
  }

  init(_ points: RadioMixPlacement.Points) {
    exit = points.exit
    overlap = Overlap(delay: 0, entry: points.entry, rate: points.rateRatio,
                      seconds: points.sourceSpan, matched: true, beats: points.bars*4)
    bars = points.bars
  }

  init(exit: Double, overlap: Overlap, bars: Int? = nil) {
    self.exit = exit + overlap.delay
    self.overlap = Overlap(delay: 0, entry: overlap.entry, rate: overlap.rate,
      seconds: overlap.seconds, matched: overlap.matched, style: overlap.style,
      bassOut: overlap.bassOut, bassIn: overlap.bassIn, beats: overlap.beats, beatLock: overlap.beatLock,
      arrangement: overlap.arrangement, loop: overlap.loop, fx: overlap.fx)
    self.bars = bars
  }
}

struct Playhead {
  var playID: UUID?
  var song: Song?
  var position = 0.0
  var duration = 0.0
  var bpm: Double?
  var rate = 1.0
  var mix = ""
  var incoming: Song?
  var incomingPosition: Double?
  var preparation: RadioTrackPreparation?
  var plannedMixPoints: MixPointStatus = .idle
  var soloStart = 0.0
  var schedule: ScheduledMix?
  var passage = false
  var layerSummary: String?
  var layerDetail: String?
  var sourceIDs: [String]?
  var decks: DeckMonitor?
  var leadChannel = 1
  var leadPeak: Float = 0

  // A transition can start partway through a buffer, after the snapshot.
  // Use the rendered channels for attribution, including a third-deck loop.
  mutating func attachRenderedDecks(_ monitor: DeckMonitor?, loop: LoopLayer?) {
    decks = monitor
    guard let monitor else { return }
    if mix.isEmpty { mix = monitor.name }
    incomingPosition = monitor.channels.first(where:{ $0.role == .incoming })?.seconds ?? incomingPosition
    var ids = [song?.id,incoming?.id].compactMap { $0 }
    if let loop, monitor.channels.contains(where:{ $0.role == .layer && ($0.active || $0.peak > 0) }) {
      ids.append(loop.request.id)
    }
    sourceIDs = ids
  }

  // Both the rolling master and recording log must respect the same
  // protected intervals. Loop and passage cues are checked during preparation.
  func presentedSources(frames: Int) -> (ids: [String], protected: Bool) {
    var ids = [String]()
    if let sourceIDs {
      for id in sourceIDs where !ids.contains(id) { ids.append(id) }
    } else {
      if let song { ids.append(song.id) }
      if !passage, !mix.isEmpty, let incoming, !ids.contains(incoming.id) { ids.append(incoming.id) }
    }
    let span = 1.06*Double(frames)/MixDeck.hz
    func blocked(_ source: Song?, _ time: Double) -> Bool {
      source?.mixIntent.protected.contains { $0.overlaps(time..<(time+span)) } == true
    }
    return (ids,blocked(song,position) || (!passage && !mix.isEmpty && blocked(incoming,incomingPosition ?? 0)))
  }

  // Keep solo display separate from overlap timing and "Next" in the queue.
  var displayedDecks: DeckMonitor? {
    if let decks { return decks }
    guard let song else { return nil }
    let row = DeckMonitor.Channel(id:leadChannel,title:song.title,artist:song.artist,role:.lead,
      seconds:position,bands:.init(repeating:1),peak:leadPeak)
    return DeckMonitor(channels:[row],name:"Lead track",beat:0,beats:0,remaining:max(0,duration-position))
  }
}

final class MixBus {
  var mixPointsEnabled = false
  var current: MixDeck? {
    didSet {
      if oldValue !== current { soloStart = current?.position ?? 0 }
      scheduledPoints = nil
    }
  }
  var queued: MixDeck? { didSet { scheduledPoints = nil } }
  private(set) var soloStart = 0.0
  private var pairProbes = [DeckProbe](repeating:DeckProbe(),count:3)
  private var pendingFX: TransitionEffects?
  private var activeFX: TransitionEffects?
  var scheduledPoints: ScheduledMix? {
    didSet {
      // Prepare private delay memory on the producer when the plan arrives.
      if let p = scheduledPoints?.overlap, !p.fx.isEmpty, p.matched, p.beats > 0, p.style == .automatic {
        pendingFX = TransitionEffects(p)
      } else { pendingFX = nil }
      if let report = scheduledPoints?.timing {
        current?.cachedTiming = report.outgoing.track
        queued?.cachedTiming = report.incoming.track
      }
    }
  }
  func fallbackStart(from out: MixDeck, to inc: MixDeck) -> Double {
    let timing = mixPointsEnabled ? out.song.mixIntent : nil
    let deadline = min(timing?.exitBefore ?? .infinity, out.duration)
    let latestStart = deadline - inc.song.handover.lead * out.speed
    return min(max(timing?.earliestExit ?? 0, latestStart), deadline - 1 / MixDeck.hz)
  }
  var plan: Overlap? {
    didSet { if plan == nil { activeFX = nil } }
  }
  var auditionMeter: AuditionMeter?
  private var performance = MixPerformance()
  private(set) var renderedDecks: DeckMonitor?
  private(set) var renderedLeadPeak: Float = 0
  // Frame in this block at which scheduled points took effect. A rejected
  // schedule or manual skip cannot authorize a rehearsal comparison.
  private(set) var scheduledStart: Int?
  private var usingMixPoints = false
  private var frame = 0
  private var frameStep = 1
  private var incomingLow = SIMD2<Float>.zero
  private var incomingResidualLow = SIMD2<Float>.zero
  private var outgoingLow = (Float(0), Float(0))
  private var fadeInFrames = 0
  private var fadeLength = 192
  // An automatic overlap consumes the incoming source up to and including
  // the final fade sample. frame can still be negative during its delay.
  var passageStart: PassageStart? {
    guard let p = plan else { return current.map { PassageStart($0, at:$0.position, rate:$0.speed) } }
    guard let inc = queued else { return nil }
    if p.style == .automatic {
      let future = max(0, Int(ceil(p.seconds * MixDeck.hz)) + 1 - max(0,frame))
      return PassageStart(inc, at:inc.position + Double(future)*inc.speed/MixDeck.hz, rate:inc.speed)
    }
    // A fade-in can apply to the whole score from its very first sample.
    return PassageStart(inc, at:inc.position, rate:inc.speed)
  }

  private func arrivalFrames(_ inc: MixDeck, _ p: Overlap) -> Int {
    let arrival = mixPointsEnabled ? inc.song.mixIntent.latestArrival : .infinity
    return max(1, Int(min(inc.remaining / 2, p.style.lead, max(0, arrival - inc.position)) * MixDeck.hz))
  }

  func continueArrival(in pcm: AVAudioPCMBuffer) {
    guard fadeInFrames > 0, let channels = pcm.floatChannelData else { return }
    for frame in 0..<min(fadeInFrames,Int(pcm.frameLength)) {
      let level = Float(fadeLength-fadeInFrames)/Float(fadeLength)
      channels[0][frame] *= level
      channels[1][frame] *= level
      fadeInFrames -= 1
    }
  }

  private var mixName: String {
    guard let plan else { return "" }
    switch plan.style {
    case .cut: return "Cut"
    case .fade: return "Fade"
    case .automatic:
      if plan.arrangement != .blend || plan.loop != nil {
        return plan.arrangement.rawValue.capitalized + (plan.loop == nil ? "" : " + loop")
      }
      return usingMixPoints ? "Phrase mix" : (plan.matched ? "Beat mix" : "Short blend")
    }
  }
  var snapshot: Playhead {
    .init(
      playID: current?.playID, song: current?.song, position: current?.position ?? 0, duration: current?.duration ?? 0,
      bpm: current?.playbackBPM, rate: current?.speed ?? 1,
      mix: mixName,
      incoming: queued?.song, incomingPosition: plan?.style == .automatic ? queued?.position : nil, preparation: current?.preparation,
      plannedMixPoints: scheduledPoints?.status ?? .idle, soloStart: soloStart, schedule: scheduledPoints,
      leadChannel:current?.channel ?? 1)
  }
  /// The producer can finish a handover before the listener hears it. Restore
  /// the deck represented by the audible buffer and keep the successor queued.
  func seek(to seconds: Double, on deck: MixDeck, rate: Double) throws -> MixDeck? {
    try deck.seek(seconds)
    var displaced: MixDeck?
    if let advanced = current, advanced !== deck {
      displaced = queued
      queued = advanced
    }
    current = deck
    soloStart = min(soloStart, deck.position)
    deck.speed = rate
    plan = nil
    frame = 0
    fadeLength = 192
    fadeInFrames = fadeLength
    return displaced
  }
  func start(_ deck: MixDeck) throws {
    if deck.position != 0 { try deck.seek(0) }
    if mixPointsEnabled { try deck.startAtRequestedEntry() }
    deck.speed = 1
    current = deck
    queued = nil
    plan = nil
    frame = 0
    fadeLength = 192
    fadeInFrames = fadeLength
  }

  // Both decks are already audible. Complete their existing gain curves before
  // loading the new target into the freed deck.
  func finishSoon() {
    guard let plan else { return }
    frame = max(0, frame)
    let left = plan.seconds * MixDeck.hz - Double(frame)
    frameStep = max(1, Int(ceil(left / (0.35 * MixDeck.hz))))
  }
  func begin(prompt: Bool = false, arrivalBy cue: Double? = nil) throws {
    guard plan == nil, let out = current, let inc = queued else { return }
    let window = mixPointsEnabled ? out.song.mixIntent.window(into: inc.song.mixIntent) : .init()
    // A manual skip overrides the outgoing schedule. Still use the incoming cue.
    var p = Overlap.plan(from: out, to: inc, prompt: prompt, window: prompt
      ? .init(earliestEntry: window.earliestEntry, latestArrival: window.latestArrival) : window)
    // A listener skip has no planning interval. Never scan PCM or touch the
    // timing cache on disk here. Only apply a known stable pair of offsets.
    if p.matched, let a = out.cachedTiming?.offsetMS, let b = inc.cachedTiming?.offsetMS {
      let change = b-p.rate*a/out.speed
      let cue = p.entry+change/1000
      if abs(change) <= 45, cue >= window.earliestEntry,
         cue+p.seconds*p.rate <= min(window.latestArrival,inc.duration) {
        p.entry = cue
      }
    }
    if let cue, !p.releases(by:cue) {
      // Prefer a shorter beat-matched overlap. If the score owns the intro,
      // fade the old lead out and let the score itself carry the fade-in.
      let reserve = MixDeck.recoveryDistance(p.rate) + 2/MixDeck.hz
      let bounded = RadioMixPlacement.Window(latestFinish:window.latestFinish,
        earliestEntry:window.earliestEntry,latestArrival:min(window.latestArrival,cue-reserve))
      p = Overlap.plan(from:out,to:inc,window:bounded)
      if !p.releases(by:cue) || p.style == .cut && inc.song.handover == .automatic {
        let left = min(out.remaining,(window.latestFinish-out.position)/out.speed)
        let room = min(cue,window.latestArrival)-window.earliestEntry-2/MixDeck.hz
        let overlap = min(left,room,2.5)
        p = Overlap(delay:0,entry:window.earliestEntry,rate:1,
          seconds:overlap >= 0.25 ? overlap : max(0.001,min(left,RadioHandover.fade.lead)),
          matched:false,style:overlap >= 0.25 ? .automatic : .fade)
      }
    }
    try begin(p, incoming: inc, usingPoints: false)
  }
  private func begin(_ p: Overlap, incoming inc: MixDeck, usingPoints: Bool) throws {
    try inc.seek(p.entry)
    pairProbes = [DeckProbe](repeating:DeckProbe(),count:3)
    inc.channel = current?.channel == 1 ? 2 : 1
    inc.speed = p.rate
    inc.beatLock = p.beatLock
    performance = MixPerformance()
    usingMixPoints = usingPoints
    activeFX = p.fx.isEmpty ? nil : pendingFX
    if p.beats > 0 { activeFX?.setBeat(p.seconds/Double(p.beats)) }
    scheduledPoints = nil
    plan = p
    frameStep = 1
    frame = -Int((p.delay * MixDeck.hz).rounded())
    incomingLow = .zero
    incomingResidualLow = .zero
    outgoingLow = (0, 0)
  }
  @discardableResult
  func render(into buffer: AVAudioPCMBuffer, holdForPassage: Bool = false,
              arrivalBy cue: Double? = nil, capture: DeckCapture? = nil) throws -> MixDeck? {
    renderedDecks = nil
    scheduledStart = nil
    renderedLeadPeak = 0
    var soloPeak: Float = 0
    var monitor: DeckMonitor?
    var peaks = SIMD3<Float>.zero
    guard let channels = buffer.floatChannelData else { return nil }
    let incoming = queued
    var count = 0
    let alpha = Float(1 - exp(-2 * .pi * 180 / MixDeck.hz))
    let kickAlpha = Float(1 - exp(-2 * .pi * 200 / MixDeck.hz))
    // Each high-pass stage uses the previous low-pass state. Normalize the
    // two stages at Nyquist so the bass cut preserves the incoming treble.
    let poleGain = 1 - kickAlpha / 2
    let passbandGain = poleGain * poleGain
    // Resolve the timing floor once per block, including while phrase analysis is pending.
    let fallback = if let current, let queued { fallbackStart(from: current, to: queued) } else { Double.infinity }
    for i in 0..<Int(buffer.frameCapacity) {
      guard let out = current else { break }
      if !holdForPassage, plan == nil, let inc = queued {
        if let points = scheduledPoints {
          if out.position >= points.exit {
            let mix = points.overlap
            let rate = mix.matched ? mix.rate * out.speed : mix.rate
            if (0.94...1.06).contains(rate) {
              let p = Overlap(delay: 0, entry: points.entry, rate: rate,
                seconds: mix.seconds / out.speed, matched: mix.matched, style: mix.style,
                bassOut: mix.bassOut, bassIn: mix.bassIn, beats: mix.beats, beatLock: mix.beatLock,
                arrangement: mix.arrangement, loop: mix.loop, fx: mix.fx)
              if p.releases(by:cue) {
                try begin(p, incoming: inc, usingPoints: points.bars != nil)
                scheduledStart = i
              } else {
                scheduledPoints = nil
                try begin(arrivalBy:cue)
              }
            } else {
              scheduledPoints = nil
            }
          }
        } else if out.position >= fallback {
          try begin(arrivalBy:cue)
        }
      }
      if out.remaining <= 0 && plan == nil {
        current = nil
        break
      }
      var (l, r) = try out.sample()
      var split = false
      if let p = plan, let inc = queued {
        if p.style != .automatic {
          // Start the new record at its requested cue once the old one reaches zero.
          let remaining = max(0, 1 - Double(frame) / (p.seconds * MixDeck.hz))
          let gain = Float(sin(remaining * .pi / 2))
          l *= gain
          r *= gain
          if remaining == 0 {
            inc.beatLock = nil
            current = inc
            queued = nil
            plan = nil
            fadeLength = arrivalFrames(inc,p)
            fadeInFrames = fadeLength
          }
        } else if frame >= 0 {
          let t = min(1, Double(frame) / (p.seconds * MixDeck.hz))
          let (a, b) = try inc.sample()
          auditionMeter?.add(l,r,a,b,frame:frame)
          var first, second, extra: SIMD2<Float>
          let gains: MixPerformance.Gains
          let loopFrame = performance.loopFrame
          if p.arrangement != .blend || p.loop != nil {
            (first,second,extra,gains) = performance.channels(SIMD2(l,r),SIMD2(a,b),plan:p,t:t)
          } else {
            let incoming = SIMD2(a, b)
            let firstHigh = incoming - incomingLow
            incomingLow += firstHigh * kickAlpha
            let secondHigh = firstHigh - incomingResidualLow
            incomingResidualLow += secondHigh * kickAlpha
            let highPassed = secondHigh * passbandGain
            outgoingLow.0 += alpha * (l - outgoingLow.0)
            outgoingLow.1 += alpha * (r - outgoingLow.1)
            let removeOut = Float(min(1, t / p.bassOut))
            // Ease back to the dry track with zero slope at both ends.
            let x = Float(max(0, (t - p.bassIn) / (1 - p.bassIn)))
            let bassReturn = x * x * (3 - 2 * x)
            let filteredIn = highPassed + (incoming - highPassed) * bassReturn
            let gOut = Float(cos(t * .pi / 2))
            let gIn = Float(sin(t * .pi / 2))
            first = (SIMD2(l,r) - SIMD2(outgoingLow.0,outgoingLow.1)*removeOut)*gOut
            second = filteredIn*gIn
            extra = .zero
            gains = (.init(1-removeOut,1,1),.init(bassReturn,1,1))
          }
          if let activeFX {
            let left = max(0,Int(ceil((p.seconds*MixDeck.hz-Double(frame))/Double(frameStep))))
            activeFX.process(&first,&second,&extra,t:t,frame:frame,remaining:left+1)
          }
          if frame % 8 == 0, p.beats > 0 {
            let period = p.seconds*MixDeck.hz/Double(p.beats)
            pairProbes[0].sample(first,vocal:nil,frame:frame,period:period)
            pairProbes[1].sample(second,vocal:nil,frame:frame,period:period)
            if p.loop != nil { pairProbes[2].sample(extra,vocal:nil,frame:frame,period:period) }
          }
          if let meter = auditionMeter {
            meter.channel(first,1,at:frame)
            meter.channel(second,2,at:frame)
            meter.channel(extra,3,at:frame)
          }
          // Measure the actual channels even when a handover begins inside the buffer.
          // Capture labels and clock once, before either deck can be reassigned.
          if monitor == nil {
            var view = DeckMonitor.pair(p,name:mixName,phase:t,step:frameStep,loopFrame:loopFrame,
                                        out:out,incoming:inc,gains:gains)
            activeFX?.capture(&view)
            monitor = view
          }
          peaks.x = max(peaks.x,abs(first.x),abs(first.y))
          peaks.y = max(peaks.y,abs(second.x),abs(second.y))
          peaks.z = max(peaks.z,abs(extra.x),abs(extra.y))
          if let capture {
            let fade = Float(fadeLength - fadeInFrames) / Float(fadeLength)
            capture.add(first*fade,deck:out.channel,frame:i)
            capture.add(second*fade,deck:inc.channel,frame:i)
            if extra != .zero { capture.add(extra*fade,deck:out.channel == 3 ? 2 : 3,frame:i) }
            split = true
          }
          let sum = first + second + extra
          l = sum.x
          r = sum.y
          if t >= 1 {
            inc.beatLock = nil
            current = inc
            queued = nil
            plan = nil
          }
        }
        frame += frameStep
      } else if out.speed != 1 {
        let step = MixDeck.recoveryStep
        out.speed += min(step, max(-step, 1 - out.speed))
      }
      // Equal-power overlap can sum correlated signals. Reserve 3 dB for the mix.
      MixPerformance.limit(&l,&r)
      let gain = Float(0.70) * Float(fadeLength - fadeInFrames) / Float(fadeLength)
      if monitor == nil { soloPeak = max(soloPeak,max(abs(l),abs(r))*gain) }
      if fadeInFrames > 0 { fadeInFrames -= 1 }
      if !split { capture?.add(SIMD2(l,r)*(gain/0.70),deck:out.channel,frame:i) }
      channels[0][i] = l * gain
      channels[1][i] = r * gain
      count += 1
      // Intercept a reserved cue, including source zero, before the next
      // frame. Never let the rest of this 4096-frame block run past it.
      if cue != nil, current !== out { break }
    }
    buffer.frameLength = UInt32(count)
    renderedLeadPeak = soloPeak / 0.70
    if var monitor {
      for i in monitor.channels.indices {
        monitor.channels[i].peak = peaks[i]
        if pairProbes[i].samples > 0 {
          let id = monitor.channels[i].id
          monitor.channels[i].reading = pairProbes[i].report(id,reacting:false,beat:monitor.beat)
        }
      }
      renderedDecks = monitor
    }
    // A planned overlap can still be counting down to its entry beat. Report the
    // incoming deck only after its gain has advanced past the first (silent) frame.
    guard count > 0, let incoming,
      (current === incoming && incoming.position > 0) || (plan?.style == .automatic && frame > frameStep)
    else { return nil }
    return incoming
  }
}
