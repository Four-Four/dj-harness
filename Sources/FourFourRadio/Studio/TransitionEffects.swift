import Foundation

// A pair may be shortened by the planner. Fractions keep gestures attached
// to the same musical event even when the number of overlap bars changes.
struct TransitionFX: Codable, Equatable, Sendable {
  enum Channel: String, Codable, Sendable { case outgoing, incoming, loop }
  struct Move: Codable, Equatable, Sendable {
    let at: Double
    var filter, echo, reverb: Float?
    var feedback, feedback_filter: Float?
  }
  let channel: Channel
  let moves: [Move]
  var echo_beats: Double?
  var feedback, decay_seconds: Float?

  var duck: Duck?

  static let regen: Object = ["type":"number","minimum":0,"maximum":0.94]
  static let unit: Object = ["type":"number","minimum":0,"maximum":1]
  static let sweep: Object = ["type":"number","minimum":-1,"maximum":1]
  static let settings: Object = [
    "echo_beats":["type":"number","enum":[0.25,0.5,0.75,1,1.5,2]] as Object,
    "feedback":regen,
    "decay_seconds":["type":"number","minimum":0.4,"maximum":5] as Object
  ]
  static func schema(loop: Bool) -> Object {
    let move: Object = ["type":"object","additionalProperties":false,"required":["at"],
      "properties":["at":unit,"filter":sweep,"echo":unit,"reverb":unit,"feedback":regen,"feedback_filter":sweep]]
    var fields = settings
    fields["duck"] = Duck.schema(pair:true)
    fields["channel"] = ["type":"string","enum":loop ? ["outgoing","incoming","loop"] : ["outgoing","incoming"]] as Object
    fields["moves"] = ["type":"array","minItems":1,"maxItems":16,"items":move] as Object
    return ["type":"array","maxItems":loop ? 3 : 2,
      "items":["type":"object","required":["channel","moves"],"properties":fields,"additionalProperties":false] as Object,
      "description":"Optional FX for a beat-matched overlap. One lane per channel. at = fraction of entire overlap, 0–1 in order. Replaces all lanes. [] clears."]
  }

  static func validate(_ beats: Double?, _ feedback: Float?, _ decay: Float?) throws {
    guard [0.25,0.5,0.75,1,1.5,2].contains(beats ?? 0.5),
          (0...0.94).contains(feedback ?? 0), (0.4...5).contains(decay ?? 1.8) else {
      throw PlayerIssue("Use echo_beats 0.25, 0.5, 0.75, 1, 1.5 or 2, feedback 0–0.94 and decay_seconds 0.4–5.")
    }
  }

  static func parse(_ raw: Any, loop: Bool) throws -> [Self] {
    guard let rows = raw as? [Object], rows.count <= 3,
          rows.allSatisfy({ row in
            guard Set(row.keys).isSubset(of:["channel","moves","echo_beats","feedback","decay_seconds","duck"]),
                  let moves = row["moves"] as? [Object], moves.count <= 16 else { return false }
            return moves.allSatisfy { Set($0.keys).isSubset(of:["at","filter","echo","reverb","feedback","feedback_filter"]) }
          }),
          let data = try? JSONSerialization.data(withJSONObject:rows),
          let list = try? JSONDecoder().decode([Self].self,from:data) else {
      throw PlayerIssue("Check fx fields, channel names and moves.")
    }
    try validate(list,loop:loop)
    return list
  }

  static func validate(_ list: [Self], loop: Bool) throws {
    guard list.count <= (loop ? 3 : 2), list.allSatisfy({ (1...16).contains($0.moves.count) }),
          Set(list.map(\.channel)).count == list.count,
          loop || !list.contains(where: { $0.channel == .loop }) else {
      throw PlayerIssue("Use one fx lane per channel with 1–16 moves. Use loop only on an audition with a third deck.")
    }
    for lane in list {
      try validate(lane.echo_beats,lane.feedback,lane.decay_seconds)
      let selfIndex = lane.channel == .outgoing ? 1 : lane.channel == .incoming ? 2 : 3
      try lane.duck?.validate(available:Set(1...(loop ? 3 : 2)).subtracting([selfIndex]))
      var last = -1.0
      for m in lane.moves {
        guard (0...1).contains(m.at), m.at > last,
              m.filter != nil || m.echo != nil || m.reverb != nil || m.feedback != nil || m.feedback_filter != nil || lane.duck != nil,
              (0...0.94).contains(m.feedback ?? 0), (-1...1).contains(m.feedback_filter ?? 0),
              (-1...1).contains(m.filter ?? 0), (0...1).contains(m.echo ?? 0), (0...1).contains(m.reverb ?? 0)
        else { throw PlayerIssue("Use increasing at fractions 0–1 with filter −1 to 1, echo or reverb 0–1.") }
        last = m.at
      }
    }
  }

  var summary: String {
    var controls = [String]()
    if moves.contains(where: { ($0.filter ?? 0) != 0 }) { controls.append("filter") }
    if moves.contains(where: { ($0.echo ?? 0) > 0 }) {
      controls.append(String(format:"%g-beat echo",echo_beats ?? 0.5))
    }
    if moves.contains(where: { ($0.reverb ?? 0) > 0 }) {
      controls.append(String(format:"%g s reverb",decay_seconds ?? 1.8))
    }
    if let duck { controls.append("duck from " + String(duck.source)) }
    return channel.rawValue + " " + (controls.isEmpty ? "dry" : controls.joined(separator:" + "))
  }

  var object: Object {
    var d: Object = ["channel":channel.rawValue,"moves":moves.map { m -> Object in
      var row: Object = ["at":m.at]
      row["filter"] = m.filter
      row["echo"] = m.echo
      row["reverb"] = m.reverb
      row["feedback"] = m.feedback
      row["feedback_filter"] = m.feedback_filter
      return row
    }]
    d["echo_beats"] = echo_beats
    d["feedback"] = feedback
    d["decay_seconds"] = decay_seconds
    if let duck { d["duck"] = duck.object }
    return d
  }
  static let brief = """
    Optional deck effects: filter sweeps from −1 low-pass via 0 dry to +1 high-pass. echo and reverb are independent 0–1 sends after EQ, filter and fader. Use echo_beats (default 0.5), feedback (0.36) and decay_seconds (1.8) per part or channel. Moves ramp smoothly from the preceding move, starting dry. Omitted values hold at that move. For a brief echo throw, anchor echo at zero before the phrase, raise it for a word or hit, then close it. The tail rings even if you close the fader. Leave room before the part or mix ends, when returns fade away. For dub, automate feedback (0–0.94) and feedback_filter (−1 low-pass, 0 open, +1 high-pass) inside the repeats, even after closing echo. A duck object on the target attenuates it from a different source. Default kick follows bass attacks (3 dB, 4 ms attack, 25 ms hold, 180 ms release, −32 dB threshold). Use full for vocal gaps, adjusting hold and release to taste. Pair FX source numbers are 1 outgoing, 2 incoming, 3 loop. For duck alone use moves [{"at":0}]. Use your judgment, including leaving things dry.
    """
}

// Allocated when a schedule is installed, never inside the sample loop.
// The playback and rehearsal buses each compile their own independent copy.
final class TransitionEffects {
  final class Lane {
    private var keys: [(Double,SIMD3<Float>)] = []
    private var index = 0
    private var filter = ChannelFilter()
    private let sends: ChannelEffects?
    let sidechain: Sidechain?
    var dub: SIMD2<Float>? { sends?.dub }
    var hasReturns: Bool { sends != nil }
    private(set) var value = SIMD3<Float>.zero
    init(_ lane: TransitionFX, beat: Double) {
      sidechain = lane.duck.map(Sidechain.init)
      var v = SIMD3<Float>.zero
      if lane.moves.first?.at != 0 { keys.append((0,v)) }
      for m in lane.moves {
        v = .init(m.filter ?? v.x,m.echo ?? v.y,m.reverb ?? v.z)
        keys.append((m.at,v))
      }
      let echo = lane.moves.contains { ($0.echo ?? 0)>0 }
      let reverb = lane.moves.contains { ($0.reverb ?? 0)>0 }
      sends = echo || reverb ? ChannelEffects(echoBeats:lane.echo_beats,feedback:lane.feedback,
        decay:lane.decay_seconds,echo:echo,reverb:reverb,beat:beat,
        moves:lane.moves.map { DubMove(beat:$0.at,feedback:$0.feedback,feedback_filter:$0.feedback_filter) }) : nil
    }
    func setBeat(_ beat: Double) { sends?.setBeat(beat) }
    func process(_ x: SIMD2<Float>, t: Double, frame: Int, remaining: Int, key: SIMD2<Float> = .zero) -> SIMD2<Float> {
      while index+1 < keys.count, keys[index+1].0 <= t { index += 1 }
      let (a,from) = keys[index]
      var v = from
      if index+1 < keys.count {
        let (b,to) = keys[index+1]
        let u = Float((t-a)/(b-a))
        v += (to-from)*(u*u*(3-2*u))
      }
      // Smooth both edges even when the model leaves a filter fully closed.
      v.x *= min(1,Float(frame)/240,Float(max(remaining-1,0))/2400)
      value = v
      let edge = min(1,Float(frame)/240,Float(max(remaining-1,0))/2400)
      let duck = sidechain?.follow(key) ?? 1
      let dry = filter.sample(x,v.x,frame:frame)*(1+(duck-1)*edge)
      return sends?.sample(dry,sends:.init(v.y,v.z),remaining:remaining,at:t) ?? dry
    }
  }

  private let outgoing, incoming, loop: Lane?
  init(_ p: Overlap) {
    let beat = p.seconds/Double(max(1,p.beats))
    func lane(_ channel: TransitionFX.Channel) -> Lane? {
      p.fx.first { $0.channel == channel }.map { Lane($0,beat:beat) }
    }
    outgoing = lane(.outgoing)
    incoming = lane(.incoming)
    loop = lane(.loop)
  }
  func setBeat(_ beat: Double) {
    outgoing?.setBeat(beat)
    incoming?.setBeat(beat)
    loop?.setBeat(beat)
  }
  func process(_ a: inout SIMD2<Float>, _ b: inout SIMD2<Float>, _ c: inout SIMD2<Float>,
               t: Double, frame: Int, remaining: Int) {
    let first = a, second = b, third = c
    func key(_ lane: Lane) -> SIMD2<Float> {
      switch lane.sidechain?.source { case 1: return first; case 2: return second; case 3: return third; default: return .zero }
    }
    if let outgoing { a = outgoing.process(first,t:t,frame:frame,remaining:remaining,key:key(outgoing)) }
    if let incoming { b = incoming.process(second,t:t,frame:frame,remaining:remaining,key:key(incoming)) }
    if let loop { c = loop.process(third,t:t,frame:frame,remaining:remaining,key:key(loop)) }
  }
  func capture(_ monitor: inout DeckMonitor) {
    for (i,lane) in [outgoing,incoming,loop].enumerated() where i < monitor.channels.count {
      guard let v = lane?.value else { continue }
      monitor.channels[i].hasReturns = lane?.hasReturns == true
      monitor.channels[i].dub = lane?.dub
      if let d = lane?.sidechain, monitor.channels.indices.contains(d.source-1) {
        let source = monitor.channels[d.source-1].id
        monitor.channels[i].trigger = source
        monitor.channels[i].reduction = -20*log10(d.gain)
      }
      monitor.channels[i].filter = v.x
      monitor.channels[i].echo = v.y
      monitor.channels[i].reverb = v.z
    }
  }
}
