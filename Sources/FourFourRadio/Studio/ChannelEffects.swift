import Foundation

// A score stores only numbers. Each producer (including each audition) owns
// its own delay lines. No device, file reads or model calls in the DSP.
struct ChannelFilter {
  private var low = SIMD2<Float>.zero
  private var alpha: Float = 1
  private var next = 0

  mutating func sample(_ x: SIMD2<Float>, _ f: Float, frame: Int) -> SIMD2<Float> {
    if frame >= next {
      let hz = f < 0 ? 20_000*pow(0.005,-f) : 20*pow(300,f)
      alpha = 1-exp(-2*Float.pi*hz/Float(MixDeck.hz))
      next = frame+32
    }
    low += (x-low)*alpha
    return x + ((f < 0 ? low : x-low)-x)*min(1,abs(f)*12)
  }
}

struct DubMove: Codable, Sendable, Equatable {
  let beat: Double
  var feedback, feedback_filter: Float?
}

struct SharedFX: Codable, Sendable, Equatable {
  var echo_beats: Double?
  var feedback, decay_seconds: Float?
  var moves: [DubMove]?

  static var schema: Object {
    var settings = TransitionFX.settings
    let move: Object = ["type":"object","additionalProperties":false,"required":["beat"],
      "properties":["beat":["type":"number"],"feedback":TransitionFX.regen,"feedback_filter":TransitionFX.sweep] as Object]
    settings["moves"] = ["type":"array","maxItems":32,"items":move] as Object
    return ["type":"object","additionalProperties":false,"properties":settings,
            "description":"One shared echo and room for all parts with shared=true. Moves use absolute passage beats."]
  }

  func validate(length: Int) throws {
    try TransitionFX.validate(echo_beats,feedback,decay_seconds)
    var previous = -1.0
    for m in moves ?? [] {
      guard (moves?.count ?? 0) <= 32, m.beat > previous, (0...Double(length)).contains(m.beat),
            m.feedback != nil || m.feedback_filter != nil, (-1...1).contains(m.feedback_filter ?? 0),
            (0...0.94).contains(m.feedback ?? 0) else {
        throw PlayerIssue("Order shared bus moves by beat. Use feedback 0–0.94 and feedback_filter −1 to 1.")
      }
      previous = m.beat
    }
  }
}

// Two independent post-fader sends. Closing a send stops new input but
// preserves what is already in the delay lines. Keep sub bass out of both.
final class ChannelEffects {
  typealias Stereo = SIMD2<Float>
  private var echo: Echo?
  private var room: Room?
  private var bass = Stereo.zero, roomBass = Stereo.zero
  var dub: Stereo? { echo?.current }
  private static let highPass = Float(1-exp(-2 * Double.pi * 185 / MixDeck.hz))

  init(echoBeats: Double?, feedback: Float?, decay: Float?, echo: Bool, reverb: Bool, beat: Double,
       moves: [DubMove] = [], start: Double = 0) {
    self.echo = echo ? Echo(beats:echoBeats ?? 0.5,feedback:feedback ?? 0.36,beat:beat,moves:moves,start:start) : nil
    room = reverb ? Room(decay:decay ?? 1.8) : nil
  }

  func inherit(_ old: ChannelEffects) {
    if let echo = old.echo { self.echo = echo }
    if let room = old.room { self.room = room }
    bass = old.bass
    roomBass = old.roomBass
  }

  func setBeat(_ beat: Double) { echo?.setBeat(beat) }

  func shape(_ move: DelayEdit, at: Double) { echo?.shape(move,at:at) }

  func sample(_ dry: Stereo, sends: Stereo, remaining: Int, at: Double = 0) -> Stereo {
    let input = dry-bass
    bass += input*Self.highPass
    return dry + returns(input*sends.x,input*sends.y,remaining:remaining,at:at)
  }

  func shared(_ delayed: Stereo, _ space: Stereo, remaining: Int, at: Double) -> Stereo {
    bass += (delayed-bass)*Self.highPass
    roomBass += (space-roomBass)*Self.highPass
    return returns(delayed-bass,space-roomBass,remaining:remaining,at:at)
  }

  private func returns(_ delayed: Stereo, _ space: Stereo, remaining: Int, at: Double) -> Stereo {
    var wet = Stereo.zero
    if let echo { wet += echo.sample(delayed,at:at)*0.72 }
    if let room { wet += room.sample(space)*0.56 }
    // No return may escape a reserved part into the next deck or a protected phrase.
    let t = Float(min(3840,max(0,remaining-1)))/3840
    return wet*(t*t*(3-2*t))
  }

  private final class Echo {
    let beats: Double
    private var keys: [(Double,Stereo)] = []
    private var cursor = 0
    private var frame = 0
    private var loopFilter = ChannelFilter()
    private(set) var current: Stereo
    private var override: (start: Double, length: Double, from: Stereo, feedback: Float?, filter: Float?)?

    func shape(_ move: DelayEdit, at: Double) {
      override = (at,move.beats ?? 0.25,current,
                  move.feedback ?? override?.feedback,move.feedback_filter ?? override?.filter)
    }
    private var line: [Stereo]
    private var index = 0
    private var length = 1
    private var tone = Stereo.zero
    init(beats: Double, feedback: Float, beat: Double, moves: [DubMove], start: Double) {
      self.beats = beats
      var value = Stereo(feedback,0)
      current = value
      keys = [(start,value)]
      for move in moves {
        value = Stereo(move.feedback ?? value.x,move.feedback_filter ?? value.y)
        if move.beat == keys.last?.0 { keys.removeLast() }
        keys.append((move.beat,value))
      }
      // Reserve tempo recovery headroom before the first live sample.
      let capacity = Int(ceil(min(4,beat*beats/0.94)*MixDeck.hz))+1
      line = .init(repeating:.zero,count:capacity)
      setBeat(beat)
    }
    func setBeat(_ beat: Double) {
      length = min(line.count,max(1,Int((beat*beats*MixDeck.hz).rounded())))
    }
    func sample(_ x: Stereo, at: Double) -> Stereo {
      while cursor+1 < keys.count, keys[cursor+1].0 <= at { cursor += 1 }
      let (a,v) = keys[cursor]
      current = v
      if cursor+1 < keys.count {
        let (b,w) = keys[cursor+1]
        let t = Float(max(0,(at-a)/(b-a)))
        current += (w-v)*(t*t*(3-2*t))
      }
      if let change = override {
        let u = Float(min(1,max(0,(at-change.start)/change.length)))
        let t = u*u*(3-2*u)
        if let value = change.feedback { current.x = change.from.x+(value-change.from.x)*t }
        if let value = change.filter { current.y = change.from.y+(value-change.from.y)*t }
      }
      let y = line[index]
      tone += (y-tone)*0.55
      // Colour only the recirculating signal. The first repeat stays intact.
      let recycle = loopFilter.sample(tone,current.y,frame:frame)
      frame += 1
      line[index] = x + recycle*min(0.94,max(0,current.x))
      index += 1
      if index == length { index = 0 }
      return tone
    }
  }

  // Four mutually coupled delay lines at 48 kHz. Orthogonal scattering
  // spreads reflections without adding energy. Per-line gain sets RT60.
  private final class Room {
    typealias Bank = SIMD4<Float>
    private final class Line {
      var data: [Float]
      var index = 0
      init(_ count: Int) { data = .init(repeating:0,count:count) }
      var output: Float { data[index] }
      func put(_ x: Float) {
        data[index] = x
        index += 1
        if index == data.count { index = 0 }
      }
    }
    private let a = Line(1429), b = Line(1789), c = Line(1999), d = Line(2357)
    private var damp = Bank.zero
    private let gain: Bank
    init(decay: Float) {
      func g(_ n: Int) -> Float { pow(0.001,Float(n)/(decay*Float(MixDeck.hz))) }
      gain = Bank(g(a.data.count),g(b.data.count),g(c.data.count),g(d.data.count))
    }
    func sample(_ x: Stereo) -> Stereo {
      let y = Bank(a.output,b.output,c.output,d.output)
      damp += (y-damp)*0.45
      let z = damp*gain
      let sum = (z.x+z.y+z.z+z.w)*0.5
      a.put(x.x*0.5+z.y-sum)
      b.put(x.y*0.5+z.z-sum)
      c.put(x.x*0.5+z.w-sum)
      d.put(-x.y*0.5+z.x-sum)
      return Stereo(y.x+y.y+y.z-y.w, y.x+y.y-y.z+y.w)*0.5
    }
  }
}
