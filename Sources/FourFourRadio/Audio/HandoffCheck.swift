import Foundation

extension DeckPassage {
  /// Static routing at the switch. Never infer that a compressor triggered
  /// or that a transient was audible from the score alone.
  var handoffChecks: [Object] {
    let scale = beat * MixDeck.hz
    let switches = leads.dropFirst().compactMap { draft.parts[$0].lead_beat }.map(Double.init)
    let bassMoves = draft.parts.flatMap { ($0.moves ?? []).filter { $0.low != nil }.map(\.beat) }
    let stemChanges = draft.parts.flatMap {
      ($0.stem_moves ?? []).filter { ($0.stem == .drums || $0.stem == .bass) && $0.gain != nil }.map(\.beat)
    }
    let positions = Set(switches + (bassMoves + stemChanges).filter { t in
      t > 0 && !switches.contains(where: { abs($0-t) <= 1 })
    })
    var automation = draft.parts.map { PassageAutomation($0,frames:scale) }
    var drums = draft.parts.map { DeckStems.automation($0,stem:.drums,frames:scale) }
    var results = [(Double,Object)]()
    for t in positions.sorted() {
      let frame = Int((t*scale).rounded())
      let active = draft.parts.indices.filter { i in
        let p = draft.parts[i]
        return Double(p.start) <= t && t < Double(p.end)
      }
      let decks = Set(active.map { draft.parts[$0].deck })
      var levels = [Object](), routes = [Object]()
      for index in active {
        let p = draft.parts[index]
        if let key = p.duck, decks.contains(key.source) {
          routes.append(["source":key.source,"target":p.deck,"part":index+1,
                         "band":key.band ?? "kick","max_reduction_db":key.depth_db ?? 3])
        }
        guard p.stem == nil || p.stem == "drums" else { continue }
        let controls = automation[index].value(at:frame)
        let v = controls.bands
        // This is a prompt to inspect a blend, never a veto on layering.
        let drumGain = drums[index].value(at:frame).bands.w
        guard drumGain*v.w*max(v.x,v.y,v.z) >= 0.1 else { continue }
        func percent(_ x: Float) -> Int { Int((x*100).rounded()) }
        // Return the fader and only non-default tone controls. A long
        // arrangement can have many unchanged settings at each switch.
        var level: Object = ["deck":p.deck,"part":index+1,"fader":percent(v.w)]
        if percent(drumGain) != 100 { level["drums"] = percent(drumGain) }
        if percent(v.x) != 100 { level["low"] = percent(v.x) }
        if percent(v.y) != 100 { level["mid"] = percent(v.y) }
        if percent(v.z) != 100 { level["high"] = percent(v.z) }
        if percent(controls.filter) != 0 { level["filter"] = percent(controls.filter) }
        levels.append(level)
      }
      guard levels.count >= 2 else { continue }
      results.append((t,["beat":t,"possible_drum_parts_pct":levels,"duck_routes":routes]))
    }
    // Keep lead changes ahead of secondary automation points in the tool reply.
    return (results.filter { switches.contains($0.0) } + results.filter { !switches.contains($0.0) })
      .prefix(8).map { $0.1 }
  }
}

/// A private rehearsal meter. Analyse individual deck contributions after
/// channel processing, including sidechain gain. Detect abrupt rises near
/// the beat without claiming to identify the instrument that made them.
final class AttackReview {
  private static let width = 192 // 4 ms at the fixed 48 kHz mix rate
  private let start: Int
  private let stop: Int
  private let period: Double
  private var energy: [SIMD8<Float>]
  private let pair: Bool
  var comparison: ComparisonMeter?
  var layers: LayerReview?
  private var probes = [Int:[DeckReading]]()
  func inspect(_ row: DeckReading, frame: Int) {
    guard frame >= start, frame < stop else { return }
    probes[row.deck,default:[]].append(row)
  }
  var deckEvidence: [Object] {
    probes.keys.sorted().compactMap { deck in
      guard let rows = probes[deck], !rows.isEmpty else { return nil }
      var row: Object = ["deck":deck,"response_active":rows.contains { $0.reacting }]
      if let value: Int = rows.map(\.low).max() { row["peak_low_db"] = value }
      if let value: Int = rows.map(\.mid).max() { row["peak_mid_db"] = value }
      if let value: Int = rows.map(\.high).max() { row["peak_high_db"] = value }
      if let value: Int = rows.compactMap(\.vocal).max() { row["vocal_stem_db"] = value }
      if let value: Int = rows.compactMap(\.attack_ms).last { row["attack_offset_ms"] = value }
      if let value: Int = rows.compactMap(\.drift_ms).last { row["drift_ms_per_beat"] = value }
      return row
    }
  }

  init(start: Int, count: Int, period: Double, pair: Bool = false) {
    self.start = start
    stop = start+count
    self.period = period
    self.pair = pair
    energy = Array(repeating:.zero,count:count/Self.width)
  }

  func add(_ value: SIMD2<Float>, channel: Int, frame: Int) {
    guard frame >= start, frame < stop else { return }
    comparison?.add(value,channel:channel,frame:frame)
    let index = (frame-start)/Self.width
    if index < energy.count {
      energy[index][channel] += value.x*value.x + value.y*value.y
    }
  }

  private struct Hit {
    let channel: Int
    let delta: Int
    let power: Float
  }

  private func attack(_ channel: Int, near center: Int) -> Hit? {
    // Look for a rise of at least 6 dB over the previous 20 ms. Use
    // stereo energy so an out-of-phase click cannot disappear on fold-down.
    var best: Hit?
    var strongest: Float = 0
    for i in (center-13)...(center+13) {
      var baseline: Float = 0
      for j in (i-5)..<i { baseline += energy[j][channel] }
      let power = (energy[i][channel]+energy[i+1][channel])*0.5
      let rise = power - baseline*0.8
      if rise > strongest, power > Float(Self.width*2)*0.0000631 {
        strongest = rise
        best = Hit(channel:channel,delta:(i-center)*4,power:power)
      }
    }
    return best
  }

  var report: Object {
    var checked = 0, events = [(beat:Int,times:[String:Int])]()
    var beat = max(0,Int(ceil(Double(start)/period)))
    while Double(beat)*period < Double(stop) {
      defer { beat += 1 }
      let center = Int(((Double(beat)*period-Double(start))/Double(Self.width)).rounded())
      guard center >= 18, center+14 < energy.count else { continue }
      checked += 1
      let hits = (1...(pair ? 3 : 5)).compactMap { attack($0,near:center) }
      guard hits.count > 1, let maximum = hits.map(\.power).max() else { continue }
      let prominent = hits.filter { $0.power >= maximum*0.016 } // Within 18 dB.
      guard prominent.count > 1 else { continue }
      var times = [String:Int]()
      for h in prominent {
        let key = pair ? ["outgoing","incoming","loop"][h.channel-1] : String(h.channel)
        times[key] = h.delta
      }
      events.append((beat,times))
    }
    // The requested handoff is usually near the middle of the excerpt.
    let middle = Double(start+stop)/(2*period)
    let examples = events.sorted { abs(Double($0.beat)-middle) < abs(Double($1.beat)-middle) }
      .prefix(4).sorted { $0.beat < $1.beat }.map { ["beat":$0.beat,"attack_ms_from_beat":$0.times] as Object }
    var data: Object = ["beats_checked":checked,"beats_with_multiple_attacks":events.count,
            "overlap_beats":events.map(\.beat),"examples":examples,
            "basis":"Channel attacks after EQ, fader and ducking, before shared returns. Timing approx. 4 ms. Other percussion can register. A missing hit is inconclusive."]
    let spreads = events.compactMap { event -> Int? in
      guard let a = event.times.values.min(), let b = event.times.values.max() else { return nil }
      return b-a
    }.sorted()
    if !spreads.isEmpty { data["median_attack_spread_ms"] = spreads[spreads.count/2] }
    return data
  }
}
