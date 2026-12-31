import AVFoundation

/// Measurements of the completed master. These are pointers to audio worth
/// checking, never a verdict on two instruments, a key, or a musical choice.
struct MixReading: Sendable {
  let start: Double
  let tracks: [String]
  let passage: String?
  let level, bass: Double
  let splitBeats: Int
  let driftMS: Int?
  var cues: [String]
  var clipID: UUID?

  var summary: Object {
    var row: Object = ["at_s":RegionMap.rounded(start),"rms_db":RegionMap.rounded(level),
                       "low_db":RegionMap.rounded(bass), "checks":cues]
    row["passage"] = passage
    row["evidence_id"] = clipID?.uuidString
    row["timing_trend_ms"] = driftMS
    if splitBeats > 0 { row["close_attacks"] = splitBeats }
    return row
  }

  static func measure(_ window: PerformanceWindow, bpm: Double, previous: Self? = nil) -> Self? {
    let n = Int(window.pcm.frameLength)
    guard n >= 48000, let channels = window.pcm.floatChannelData else { return nil }
    // 4 ms bins, stereo power. Use a low-pass envelope to find attacks.
    var low = SIMD2<Float>.zero, power = 0.0, bass = 0.0, bin: Float = 0
    var envelope = [Float]()
    envelope.reserveCapacity(n/192)
    var peak: Float = 0
    for i in 0..<n {
      let x = SIMD2(channels[0][i],channels[1][i])
      low += (x-low)*0.016
      let p = (low*low).sum()
      power += Double((x*x).sum())
      bass += Double(p)
      bin += p
      peak = max(peak,abs(x.x),abs(x.y))
      if i%192 == 191 { envelope.append(bin); bin = 0 }
    }
    guard power.isFinite, bass.isFinite else { return nil }
    let db = RegionAudio.db(power/Double(2*n)), lowDB = RegionAudio.db(bass/Double(2*n))
    var cues = [String]()
    if let previous, abs(window.start-previous.start-2) < 0.01 {
      if abs(db-previous.level) >= 4 { cues.append(db > previous.level ? "level rise" : "level dip") }
      if abs(lowDB-previous.bass) >= 6 { cues.append(lowDB > previous.bass ? "bass rise" : "bass dip") }
    }
    if peak >= 0.99 { cues.append("near full scale") }
    if db < -55 { cues.append("very quiet") }
    let times = timing(envelope,bpm:bpm)
    // One kick sample can have a second lobe 60 ms after the first.
    // The master envelope alone cannot attribute the pair to separate decks.
    if times.split >= 3 { cues.append("paired low peaks (can come from one kick)") }
    if times.drift != nil { cues.append("bass pulse moving against tempo") }
    // Routing can suggest where to investigate. It cannot prove there are
    // words in a vocal stem, or that all open parts are making sound.
    if window.moments.filter({ ($0.vocalRoutes ?? 0) > 1 }).count >= 3 { cues.append("multiple open vocal routes") }
    if window.moments.filter({ ($0.strongParts ?? 0) >= 4 }).count >= 3 { cues.append("four or more prominent parts") }
    let signals = window.moments.compactMap(\.signals)
    if signals.filter({ $0.filter { ($0.vocal ?? -100) > -36 }.count >= 2 }).count >= 2 {
      cues.append("overlapping vocal stem energy")
    }
    for (band,path) in [("low",\DeckReading.low),("mid",\DeckReading.mid),("high",\DeckReading.high)] {
      // Avoid treating several pads on channel 5 as competing decks.
      var loud = 0
      for span in signals {
        let present = span.filter { $0[keyPath:path] > -22 }.map(\.deck)
        if Set(present).count > 1 { loud += 1 }
      }
      if loud >= 3 { cues.append("sustained \(band) energy on multiple decks") }
    }
    let names = Set(window.moments.compactMap(\.passage))
    return Self(start:window.start,tracks:window.ids,passage:names.count == 1 ? names.first : nil,
                level:db,bass:lowDB,splitBeats:times.split,driftMS:times.drift,cues:cues)
  }

  static func timing(_ envelope: [Float], bpm: Double) -> (split:Int,drift:Int?) {
    guard (50...200).contains(bpm), envelope.count > 10 else { return (0,nil) }
    // A single bass note has several power peaks inside 90 ms. Integrate
    // over 16 ms before looking for a new attack after a distinct dip.
    var power = [Float](repeating:0,count:envelope.count)
    for i in 2..<(envelope.count-1) {
      power[i] = envelope[i-2]+envelope[i-1]+envelope[i]+envelope[i+1]
    }
    guard let high = power.max(), high > 0.04 else { return (0,nil) }
    var hits = [Int]()
    for i in 4..<(power.count-2) where power[i] > high*0.12 {
      let p = power[i]
      guard p > power[i-1], p >= power[i+1], p > 2.8*(power[max(0,i-6)...(i-3)].min() ?? p),
            i-(hits.last ?? -20) >= 6 else { continue }
      hits.append(i)
    }
    let period = 15000/bpm
    // Only count pairs that recur at the same beat phase with similar
    // separation. A run of unrelated transients is common in a full mix.
    var pairs = [(start:Int, gap:Int)]()
    for (a,b) in zip(hits,hits.dropFirst()) where b-a <= 22 {
      let valley = power[(a+1)..<b].min() ?? .infinity
      if 2.8*valley < min(power[a],power[b]) { pairs.append((a,b-a)) }
    }
    var close = 0
    for first in pairs {
      var count = 1, lastBeat = 0
      for next in pairs where next.start > first.start && abs(next.gap-first.gap) <= 1 {
        let span = Double(next.start-first.start)
        let beats = Int((span/period).rounded())
        if beats > lastBeat && abs(span-Double(beats)*period) <= 2 {
          lastBeat = beats
          count += 1
        }
      }
      close = max(close,count)
    }
    // Only report a trend when the pulse consistently gains or loses time.
    var best = [Int]()
    for index in hits.indices {
      var train = [hits[index]]
      for t in hits.dropFirst(index+1) {
        let error = Double(t-train.last!) - period
        if error > 5 { break }
        if error >= -5 { train.append(t) }
      }
      if train.count > best.count { best = train }
    }
    guard best.count >= 5 else { return (close,nil) }
    let gaps = zip(best,best.dropFirst()).map { Double($1-$0)-period }
    let delta = gaps.reduce(0,+)*4
    guard abs(delta) >= 24, gaps.allSatisfy({ (delta > 0 ? $0 : -$0) >= -0.5 }) else { return (close,nil) }
    return (close,Int(delta.rounded()))
  }
}

/// Sample the recent ring on the utility pool. A busy machine skips a check
/// instead of accumulating audio buffers or delaying the output producer.
final class MixMonitor: @unchecked Sendable {
  private let lock = NSLock()
  private var generation = 0, pending = false
  private var readings = [MixReading]()
  private var windows = [(UUID,PerformanceWindow)]()

  // Keep the same four seconds the monitor already measured. Frequent level
  // warnings can evict a good musical example long before the next DJ turn.
  private struct Handoff {
    let id: UUID
    let window: PerformanceWindow
    let from, to: String
    let switchTime: Double
    let checks: [String]
    var offered = false
    var observation: String?

    var info: Object {
      var row: Object = ["evidence_id":id.uuidString, "from":from, "to":to,
                         "at_s":window.start, "switch_s":switchTime, "seconds":4]
      if !checks.isEmpty { row["checks"] = checks }
      row["observation"] = observation
      return row
    }
  }
  private var handoffs = [Handoff]()

  var recentHandoffs: [Object] { lock.withLock { handoffs.map(\.info) } }

  func offerLatest() -> Object? {
    lock.withLock {
      guard let last = handoffs.indices.last, !handoffs[last].offered else { return nil }
      handoffs[last].offered = true
      return handoffs[last].info
    }
  }

  func reviewed(_ id: UUID, observation: String?) {
    lock.withLock {
      guard let index = handoffs.firstIndex(where:{ $0.id == id }) else { return }
      handoffs[index].offered = true
      if let observation { handoffs[index].observation = String(observation.prefix(240)) }
    }
  }

  var observations: [Object] {
    lock.withLock {
      Array(handoffs.compactMap { h -> Object? in
        guard let text = h.observation else { return nil }
        return ["from":h.from, "to":h.to, "observation":text]
      }.suffix(2))
    }
  }

  func clip(_ id: UUID) -> PerformanceWindow? {
    lock.withLock { handoffs.first { $0.id == id }?.window ?? windows.first { $0.0 == id }?.1 }
  }
  func reset() {
    lock.withLock {
      generation &+= 1
      readings.removeAll()
      windows.removeAll()
      handoffs.removeAll()
    }
  }

  // Called under lock on the utility queue. Four-second windows overlap by
  // two seconds. Choose the middle two so we get both sides exactly once.
  private func retain(_ sample: PerformanceWindow, reading: inout MixReading) {
    let change = zip(sample.moments,sample.moments.dropFirst()).first { a,b in
      a.lead != b.lead && (1..<3).contains(b.time-sample.start)
    }
    guard change != nil || !reading.cues.isEmpty else { return }
    let id = UUID()
    reading.clipID = id
    if let (a,b) = change, let from = a.lead, let to = b.lead {
      handoffs.append(Handoff(id:id,window:sample,from:from,to:to,switchTime:b.time,checks:reading.cues))
      if handoffs.count > 3 { retire(handoffs.removeFirst().id) }
    }
    if !reading.cues.isEmpty {
      windows.append((id,sample))
      if windows.count > 8 { retire(windows.removeFirst().0) }
    }
  }

  // A warning and a handoff can share one buffer. Retire its ID only once
  // both caches have released it, without doing work on every UI refresh.
  private func retire(_ id: UUID) {
    guard !windows.contains(where:{ $0.0 == id }), !handoffs.contains(where:{ $0.id == id }),
          let i = readings.firstIndex(where:{ $0.clipID == id }) else { return }
    readings[i].clipID = nil
  }

  func submit(end: Int, bpm: Double, mix: RecentMix) {
    let job = lock.withLock { () -> (Int, MixReading?)? in
      guard !pending else { return nil }
      pending = true
      return (generation,readings.last)
    }
    guard let (token,prior) = job else { return }
    DispatchQueue.global(qos:.utility).async { [weak mix] in
      let sample = try? mix?.review(start:Double(end)/MixDeck.hz-4,seconds:4)
      let value = sample.flatMap { MixReading.measure($0,bpm:bpm,previous:prior) }
      self.lock.withLock {
        self.pending = false
        guard self.generation == token else { return }
        if var value {
          if let sample { self.retain(sample,reading:&value) }
          self.readings.append(value)
          if self.readings.count > 32 { self.readings.removeFirst() }
        } else { self.readings.removeAll() }
      }
    }
  }

  var recent: [MixReading] { lock.withLock { readings } }
  func evidence(from: String, to: String, end: Double) -> String? {
    let rows = recent.filter { end-$0.start <= 12 && $0.start+4 <= end &&
      $0.tracks.contains(from) && $0.tracks.contains(to) }
    return Self.evidence(rows)
  }
  static func evidence(_ rows: [MixReading]) -> String? {
    let flagged = rows.filter { !$0.cues.isEmpty }
    guard let selected = flagged.last ?? rows.last else { return nil }
    var facts = selected.summary
    // Do not assign a warning to the last (often clean) block or save an
    // ephemeral clip ID in permanent memory.
    facts.removeValue(forKey:"evidence_id")
    if flagged.count > 1 {
      facts["other_windows"] = flagged.dropLast().map { $0.summary.filter { $0.key != "evidence_id" } }
    }
    return try? Director.json(facts)
  }
}
