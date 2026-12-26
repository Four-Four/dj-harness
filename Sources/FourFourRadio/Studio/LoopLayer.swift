import Foundation

/// A third deck is bounced on the audition worker. The producer only indexes
/// immutable stereo PCM. A loop never enters the queue or consumes a radio slot.
struct LoopRequest: Codable, Sendable {
  let id: String
  let start: Double
  let beats: Int
  let fromBar: Int
  let untilBar: Int
  let level: Float
  let bands: SIMD3<Float>
  let bassSwap: Range<Int>?

  static let brief = """
    An optional third deck can carry a rhythm across the change or introduce a detail that belongs to neither main record. Use a distinct recording from find_loop_sources, a supplied library result or a deck. The player preserves pitch. A loop needs an automatic beat-matched overlap of at least 8 bars with a known alignment.expected_gap_ms within ±12 ms after adjustments. The Mac checks this, even on a first audition.

    You control loop.low, loop.mid and loop.high independently (0–1). The default keeps the bass on the main records. If the drum loop has the better kick, you can give it the low end for any bars inside the loop with loop.bass_swap, e.g. {"from_bar":4,"until_bar":8}. The Mac clears both main lows, brings up the loop low, then returns to the underlying mix. Choose by ear. Set loop.level to balance the kick. With based_on you can send just the changed loop fields without id.

    Set loop.start_seconds in the third recording. Count from_bar and until_bar from bar 0 of the overlap. When adding a loop, place the clip inside its bar range using offset_seconds from the start of the mix. You can compare the same passage without the loop using based_on and remove_loop. If a loop fails verification, another passage or the original pair may work better.
    """

  static var schema: Object {
    let band: Object = ["type":"number","minimum":0,"maximum":1]
    let swap: Object = ["type":"object","additionalProperties":false,
      "properties":["from_bar":["type":"integer","minimum":0,"maximum":63] as Object,
                    "until_bar":["type":"integer","minimum":1,"maximum":64] as Object],
      "required":["from_bar","until_bar"]]
    let props: Object = [
      "id":["type":"string","description":"A supplied recording ID distinct from both main tracks."],
      "start_seconds":["type":"number","minimum":0,"maximum":86_400,
        "description":"The player needs a grid downbeat within 2 seconds of this cue and enough beats to finish the loop. Leave the loop plus 20 ms clear of protected passages and the file end."] as Object,
      "beats":["type":"integer","enum":[4,8]] as Object,
      "from_bar":["type":"integer","minimum":0,"maximum":63,"description":"First overlap bar to play, counting from 0."] as Object,
      "until_bar":["type":"integer","minimum":1,"maximum":64,
        "description":"Exclusive end within the overlap. Allow at least one complete loop, 1 bar for 4 beats or 2 bars for 8 beats."] as Object,
      "level":["type":"number","minimum":0.05,"maximum":1,"description":"Overall loop gain. Default 0.25."] as Object,
      "low":band, "mid":band, "high":band,
      "bass_swap":["anyOf":[swap,["type":"null"] as Object],
        "description":"Optional [from_bar,until_bar) within the loop, in overlap bars. Main lows yield to the loop. Loop low defaults to 1 here and is cut outside. Use null to undo the swap. Without a swap the loop EQ is independent of the main records."] as Object]
    return ["type":"object","additionalProperties":false,"properties":props,
      "description":"For a new loop supply id, start_seconds, beats, from_bar and until_bar. EQ defaults to 0/0.72/1. With based_on omit id to edit only the supplied fields. The player checks for repeating attacks, grid deviations under 8 ms, a playback rate of 0.94–1.06 and a loop duration of 0.5–8 seconds at the mix tempo."]
  }
  var fields: Object {
    var row: Object = ["id":id,"start_seconds":start,"beats":beats,"from_bar":fromBar,"until_bar":untilBar,
      "level":level,"low":bands.x,"mid":bands.y,"high":bands.z]
    if let bassSwap { row["bass_swap"] = ["from_bar":bassSwap.lowerBound,"until_bar":bassSwap.upperBound] }
    return row
  }

  var summary: String {
    var text = String(format:"Loop EQ %.0f/%.0f/%.0f%% · level %.0f%%",bands.x*100,bands.y*100,bands.z*100,level*100)
    if let bassSwap { text += " · loop bass from bar \(bassSwap.lowerBound) to \(bassSwap.upperBound) (exclusive)" }
    return text
  }

  init(_ fields: Object, revising prior: Self? = nil) throws {
    var raw = fields
    if let prior, fields["id"] == nil {
      raw = prior.fields.merging(fields) { _, new in new }
      // Switching the role changes the default low, but a timing-only
      // revision of an existing swap keeps the chosen bass level.
      if let change = fields["bass_swap"], fields["low"] == nil,
         change is NSNull || prior.bassSwap == nil { raw["low"] = nil }
    }
    func number(_ key: String) -> Double? {
      guard let v = raw[key] as? NSNumber, CFGetTypeID(v) != CFBooleanGetTypeID(), v.doubleValue.isFinite else { return nil }
      return v.doubleValue
    }
    guard let id = raw["id"] as? String, !id.isEmpty,
          let start = number("start_seconds"), (0...86_400).contains(start),
          let count = number("beats"), [4.0,8.0].contains(count),
          let first = number("from_bar").flatMap(Int.init(exactly:)),
          let last = number("until_bar").flatMap(Int.init(exactly:)),
          first >= 0, first < last, last <= 64, last-first >= Int(count)/4,
          let gain = raw["level"] == nil ? 0.25 : number("level"), (0.05...1).contains(gain)
    else { throw PlayerIssue("Use a third recording, 4 or 8 beats, valid overlap bars and a level of 0.05–1.") }
    if let window = raw["bass_swap"], !(window is NSNull) {
      guard let pair = window as? Object, pair.count == 2,
            let startBar = pair["from_bar"] as? NSNumber, CFGetTypeID(startBar) != CFBooleanGetTypeID(),
            let stopBar = pair["until_bar"] as? NSNumber, CFGetTypeID(stopBar) != CFBooleanGetTypeID(),
            let a = Int(exactly:startBar.doubleValue), let b = Int(exactly:stopBar.doubleValue),
            first <= a, a < b, b <= last else {
        throw PlayerIssue("Choose whole bass_swap bars inside the loop, with from_bar before until_bar.")
      }
      bassSwap = a..<b
    } else { bassSwap = nil }
    func band(_ key: String, _ fallback: Double) throws -> Float {
      guard raw[key] != nil else { return Float(fallback) }
      guard let value = number(key), (0...1).contains(value) else {
        throw PlayerIssue("Loop EQ settings must be numbers from 0 to 1.")
      }
      return Float(value)
    }
    bands = try SIMD3(band("low",bassSwap == nil ? 0 : 1),band("mid",0.72),band("high",1))
    guard bassSwap == nil || bands.x > 0 else {
      throw PlayerIssue("Give the loop a positive low for a bass swap, or omit bass_swap.")
    }
    self.id = id
    self.start = start
    beats = Int(count)
    fromBar = first
    untilBar = last
    level = Float(gain)
  }
}

/// A short, smooth handover straddles the quiet space before each downbeat.
/// Express it in overlap phase, so audition, output and meters use one clock.
struct LoopBassSwap: Sendable {
  private let enter: Double
  private let leave: Double
  private let step: Double

  init(_ window: Range<Int>, bars: Int) {
    step = 0.125 / Double(bars*4)
    // At bar zero there is no earlier audio we can change.
    enter = max(step,Double(window.lowerBound)/Double(bars) - step)
    leave = Double(window.upperBound)/Double(bars) - step
  }

  private func rise(_ d: Double) -> Float {
    let v = Float(min(1,max(0,d/step)))
    return v*v*(3-2*v)
  }
  func mainLow(at t: Double) -> Float {
    rise(max(enter-t,t-leave))
  }
  func loopLow(at t: Double) -> Float {
    rise(min(t-enter,leave-t))
  }
}

struct LoopLayer: Sendable {
  let request: LoopRequest
  let title: String
  let artist: String
  let cue: Double
  let speed: Double
  let period: Double
  let start: Double
  let end: Double
  let frames: [SIMD2<Float>]
  let swap: LoopBassSwap?
  private let bass: [SIMD2<Float>]
  private let fadeIn: Double
  private let fadeOut: Double
  var metadata: Object {
    var row = request.fields
    row["cue_seconds"] = cue
    row["rate"] = speed
    return row
  }

  func bands(at t: Double) -> SIMD3<Float> {
    var eq = request.bands
    if let swap { eq.x *= swap.loopLow(at:t) }
    return eq
  }

  static func prepare(_ request: LoopRequest, song: Song, plan: ScheduledMix) throws -> Self {
    let p = plan.overlap
    guard request.id == song.id, let bars = plan.bars, bars >= 8, p.matched,
          p.style == .automatic, request.untilBar <= bars,
          let report = plan.timing, let gap = report.predictedMS,
          abs(gap-report.appliedMS-report.advanceMS) <= 12, let attackMS = report.outgoing.offsetMS
    else { throw PlayerIssue("A loop needs a verified long overlap, a close beat match and bars within the overlap.") }
    let deck = try MixDeck(song)
    let g = deck.beats
    let n = request.beats
    guard let i = g.indices.filter({g[$0].downbeat && $0+n < g.count})
            .min(by:{abs(g[$0].time-request.start) < abs(g[$1].time-request.start)}),
          abs(g[i].time-request.start) <= 2 else { throw PlayerIssue("No complete loop near that downbeat.") }
    let span = g[i+n].time-g[i].time
    let duration = p.seconds*Double(n)/Double(bars*4)
    let rate = span/duration
    guard (0.94...1.06).contains(rate), (0..<n).allSatisfy({
      abs(g[i+$0].time-g[i].time-Double($0)*span/Double(n)) < 0.008
    }), (0.5...8).contains(duration) else { throw PlayerIssue("Choose a steadier loop closer to the blend tempo.") }
    let analysis = try BeatTiming(song.url)
    let local = try analysis.measure(g[i..<(i+n)].map(\.time))
    guard let attack = local.offsetMS, local.hits >= n/2 else {
      throw PlayerIssue("No clear repeating attacks in this loop. Try a more percussive passage.")
    }
    let anchor = attackMS-report.exitShiftMS
    let cue = g[i].time+(attack-rate*anchor)*0.001
    guard cue >= 0, cue+span+0.02 < deck.duration,
          !song.mixIntent.protected.contains(where:{$0.overlaps(cue..<(cue+span+0.02))}) else {
      throw PlayerIssue("Loop exceeds the usable recording. Try a different downbeat.")
    }
    try deck.seek(cue)
    deck.speed = rate
    deck.beatLock = BeatLock(first:anchor*MixDeck.hz/1000,period:duration*MixDeck.hz/Double(n))
    let period = duration*MixDeck.hz
    let count = Int(period.rounded()), seam = 240
    var frames = [SIMD2<Float>]()
    frames.reserveCapacity(count+seam)
    let swap = request.bassSwap.map { LoopBassSwap($0,bars:bars) }
    var bass = [SIMD2<Float>]()
    if swap != nil { bass.reserveCapacity(count+seam) }
    var bands = request.bands
    if swap != nil { bands.x = 0 }
    var eq = PerformanceEQ()
    for i in 0..<(count+seam) {
      if i%4096 == 0 { try Task.checkCancellation() }
      let (l,r) = try deck.sample()
      let raw = SIMD2(l,r)
      let filtered = eq.split(raw)
      frames.append(PerformanceEQ.combine(raw, filtered, bands))
      // Store the requested low contribution separately only for timed
      // swaps. No filter reset or extra file read at either handover.
      if swap != nil { bass.append((raw-filtered.cut)*request.bands.x) }
    }
    // Blend the continuation into the loop head without shortening its period.
    func closeSeam(_ samples: inout [SIMD2<Float>]) {
      for i in 0..<seam {
        let f = Float(0.5-0.5*cos(.pi*Double(i)/Double(seam)))
        samples[i] = samples[count+i]*(1-f)+samples[i]*f
      }
      samples.removeLast(seam)
    }
    closeSeam(&frames)
    if swap != nil { closeSeam(&bass) }
    // Keep the fader up for the bass window, even on a 64-bar mix.
    // At the loop edges retain only a short, click-free fade.
    let start = Double(request.fromBar)/Double(bars), end = Double(request.untilBar)/Double(bars)
    let fade = min(0.025,(end-start)*0.2)
    var fadeIn = fade, fadeOut = fade
    if let window = request.bassSwap {
      fadeIn = min(fade,max(0.005/p.seconds,Double(window.lowerBound-request.fromBar)/Double(bars)))
      fadeOut = min(fade,max(0.005/p.seconds,Double(request.untilBar-window.upperBound)/Double(bars)))
    }
    return Self(request:request,title:song.title,artist:song.artist,cue:cue,speed:rate,period:period,
      start:start,end:end,frames:frames,swap:swap,bass:bass,fadeIn:fadeIn,fadeOut:fadeOut)
  }

  func gain(at phase: Double) -> Float {
    guard phase >= start, phase < end else { return 0 }
    let v = Float(min(1,min((phase-start)/fadeIn,(end-phase)/fadeOut)))
    return request.level*v*v*(3-2*v)
  }

  func sample(phase: Double, frame: Int) -> SIMD2<Float> {
    let gain = gain(at:phase)
    guard gain > 0 else { return .zero }
    // Reference every repeat to the absolute output frame to avoid rounded
    // sample counts accumulating across long blends.
    let cycles = Double(frame)/period - Double(request.fromBar*4)/Double(request.beats)
    let pos = (cycles-floor(cycles))*Double(frames.count)
    let i = min(Int(pos),frames.count-1)
    let next = i+1 == frames.count ? 0 : i+1
    let f = Float(pos-Double(i))
    var signal = frames[i]+(frames[next]-frames[i])*f
    if let swap {
      signal += (bass[i]+(bass[next]-bass[i])*f)*swap.loopLow(at:phase)
    }
    return signal*gain
  }
}
