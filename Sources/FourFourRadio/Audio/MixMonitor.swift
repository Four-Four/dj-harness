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

  var summary: Object {
    var row: Object = ["at_s":RegionMap.rounded(start),"rms_db":RegionMap.rounded(level),
                       "low_db":RegionMap.rounded(bass), "checks":cues]
    row["passage"] = passage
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
    if times.split >= 3 { cues.append("repeated close bass attacks") }
    if times.drift != nil { cues.append("bass pulse moving against tempo") }
    // Routing can suggest where to investigate. It cannot prove there are
    // words in a vocal stem, or that all open parts are making sound.
    if window.moments.filter({ ($0.vocalRoutes ?? 0) > 1 }).count >= 3 { cues.append("multiple open vocal routes") }
    if window.moments.filter({ ($0.strongParts ?? 0) >= 4 }).count >= 3 { cues.append("four or more prominent parts") }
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
  func reset() { lock.withLock { generation &+= 1; readings.removeAll() } }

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
        if let value {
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
    guard let last = rows.last else { return nil }
    var facts = last.summary
    facts["checks"] = Array(Set(rows.flatMap(\.cues))).sorted()
    return try? Director.json(facts)
  }
}
