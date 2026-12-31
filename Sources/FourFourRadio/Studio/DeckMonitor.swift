import Foundation

/// One immutable view of the audio in a scheduled output buffer. No file readers,
/// playback objects or references to the producer make it to the view.
struct DeckMonitor: Sendable {
  struct Sample: Sendable {
    let name, key: String
    let source, length: Double
    let pattern: UInt16
    let cell, number, total: Int
    let repeatBeats: Double?
    let playing: Bool
    let pitch: Int
    let reverse: Bool
    let velocity: Float
    var instrument: String?
    var laneShifts: String?
    var pitchMode: String?
    var sliceLane: String?
    var slice: Int?
    var grooveLabel: String?

    var sliceLabel: String? {
      guard let slice, let sliceLane else { return nil }
      if slice == 0 { return "\(sliceLane) · rest" }
      return "\(sliceLane) · slice \(abs(slice))" + (slice < 0 ? " reversed" : "")
    }
  }
  struct Channel: Identifiable, Sendable {
    enum Role: Sendable { case lead, incoming, outgoing, layer }
    enum State: Equatable, Sendable { case playing, waiting(Double), finished }
    let id: Int
    let title: String
    let artist: String
    let role: Role
    var state: State = .playing
    var stem: String?
    var stemLevels: DeckStems.Levels?
    var loop: Int?
    var loopBeat: Int?
    var seconds: Double
    var bands: SIMD3<Float>
    var filter: Float = 0
    var echo: Float = 0
    var reverb: Float = 0
    var gain: Float?
    var peak: Float = 0

    // Set notes and lead tracking use source activity. A ringing effect
    // can light the meter without extending or retriggering a layer.
    var hasReturns = false
    var trigger: Int?
    var reduction: Float = 0
    var dub: SIMD2<Float>?
    var shared = false
    var summedPeak: Float?
    var padIndex: Int?
    var rate: Double = 1
    var otherPads: [Channel] = []
    var sample: Sample?
    var answering: Int?
    var reading: DeckReading?
    var returnOnly: Bool { state == .finished && hasReturns && peak > 0.0001 }
    var active: Bool { state == .playing }
    var effectsLabel: String {
      if !active { return "" }
      var labels = [String]()
      if reading?.reacting == true { labels.append("AUTO") }
      if abs(filter) > 0.01 { labels.append(filter > 0 ? "HP" : "LP") }
      if echo > 0.01 { labels.append(shared ? "S" : "E") }
      if let answering { labels.append("A\(answering)") }
      if trigger != nil { labels.append(reduction >= 0.5 ? "↓" + String(Int(reduction.rounded())) : "SC") }
      if reverb > 0.01 { labels.append("R") }
      return labels.joined(separator:" ")
    }
    var part: String {
      if returnOnly { return "FX tail" }
      if sample != nil { return otherPads.isEmpty ? (sample?.instrument ?? "Sample") : "\(otherPads.count+1) pads" }
      if let stem { return stem.capitalized }
      switch role {
      case .lead: return "Lead"
      case .incoming: return "Incoming"
      case .outgoing: return "Outgoing"
      case .layer: return loop == nil ? "Layer" : "Loop"
      }
    }
  }
  var channels: [Channel]
  var allParts: [Channel] { channels.flatMap { [$0] + $0.otherPads } }
  var busDub: SIMD2<Float>?
  var busPeak: Float = 0
  let name: String
  let beat: Double
  let beats: Int
  let remaining: Double
  var nextLead: (deck: Int, seconds: Double)?
  var lead: Int? { channels.first { $0.active && $0.role == .lead }?.id }
  var count: Int { channels.filter(\.active).count }
  var bar: Int? {
    guard beats >= 4 else { return nil }
    return 1 + max(0, min(beats-1,Int(beat)))/4
  }

  /// 'peak' is taken after each channel's controls and before summing.
  /// A paused or disconnected device must never show a frozen signal.
  func hasOutput(_ output: OutputState) -> Bool {
    if output.playing, case .active = output.routeStatus { return true }
    return false
  }

  static func pair(_ p: Overlap, name: String, phase t: Double, step: Int, loopFrame: Int,
                   out: MixDeck, incoming: MixDeck, gains: MixPerformance.Gains) -> Self {
    let span = p.seconds / Double(step)
    let remaining = (1-t)*span
    let sample = 1/MixDeck.hz
    var rows = [
      Channel(id:out.channel, title:out.song.title, artist:out.song.artist, role:.lead,
        seconds:max(0,out.position-out.speed*sample), bands:gains.out),
      Channel(id:incoming.channel, title:incoming.song.title, artist:incoming.song.artist, role:.incoming,
        seconds:max(0,incoming.position-incoming.speed*sample), bands:gains.incoming)
    ]
    if let loop = p.loop {
      let state: Channel.State = t < loop.start ? .waiting((loop.start-t)*span) : t >= loop.end ? .finished : .playing
      let count = loop.request.beats
      let cycles = Double(loopFrame)/loop.period - Double(loop.request.fromBar*4)/Double(count)
      let phase = cycles-floor(cycles)
      rows.append(Channel(id:out.channel == 3 ? 2 : 3, title:loop.title, artist:loop.artist, role:.layer, state:state,
        loop:count, loopBeat:1+min(count-1,Int(phase*Double(count))),
        seconds:loop.cue + phase*loop.period*loop.speed*sample, bands:loop.bands(at:t),gain:loop.gain(at:t)))
    }
    return Self(channels:rows, name:name, beat:t*Double(p.beats), beats:p.beats,
                remaining:remaining, nextLead:(incoming.channel,remaining))
  }
}
