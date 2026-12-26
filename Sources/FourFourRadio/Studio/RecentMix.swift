import AVFoundation

/// Retain only completed master buffers. A seek can discard queued buffers
/// without ever putting them here. One clock continues across lead changes.
/// The producer adds one reference per block. The preparation job copies the
/// requested interval after releasing the lock, never on the device callback.
final class RecentMix: @unchecked Sendable {
  private struct Block {
    let audio: AVAudioPCMBuffer
    let ids: [String]
    let decks: DeckMonitor?
    let passage: String?
    let protected: Bool
    let first: Int
    let start, end: Double
    func offset(_ beat: Double) -> Int {
      let t = max(0,min(1,(beat-start)/(end-start)))
      return Int((t*Double(audio.frameLength)).rounded())
    }
  }
  private let lock = NSLock()
  private var ring = [Block?](repeating:nil,count:2560)
  private var first = 0, count = 0, frame = 0
  private var beat = 0.0
  private var lastScore: DeckPassage?
  private var lastOrigin: Int?
  private var lastSpan: Range<Int>?
  func presentedStart(_ id: String, beat: Double, seconds: Int) throws -> Double {
    try lock.withLock {
      guard let score = lastScore, score.name == id, let origin = lastOrigin, let span = lastSpan else {
        throw PlayerIssue("Only the last played passage can align by beat. Supply start_seconds for another reference.")
      }
      guard (1...12).contains(seconds), (0...Double(score.draft.length)).contains(beat) else { throw PlayerIssue("Check passage beat.") }
      let target = origin+Int((beat*score.beat*MixDeck.hz).rounded())
      guard span.contains(target), target+48000*seconds <= span.upperBound else {
        throw PlayerIssue("That beat range has not played on this version. Check review_performance.")
      }
      return Double(target)/MixDeck.hz
    }
  }
  func playedScore(_ name: String) -> DeckPassage? {
    lock.withLock { lastScore?.name == name ? lastScore : nil }
  }

  func clear() {
    lock.withLock {
      while count > 0 { discardFirst() }
      lastScore = nil
      lastSpan = nil
      lastOrigin = nil
    }
  }

  private func discardFirst() {
    ring[first] = nil
    first = (first+1)%ring.count
    count -= 1
  }

  func append(_ pcm: AVAudioPCMBuffer, head: Playhead, score: DeckPassage? = nil) {
    guard pcm.frameLength > 0, let song = head.song else { return }
    let (ids,reserved) = head.presentedSources(frames:Int(pcm.frameLength))
    let rate = head.bpm ?? song.bpm ?? 120
    let bpm = (40...300).contains(rate) ? rate : 120
    lock.withLock {
      let next = beat + Double(pcm.frameLength)*bpm/(60*MixDeck.hz)
      while count > 0 && (count == ring.count || ring[first]!.end <= next-128) { discardFirst() }
      if let score {
        let origin = frame-Int(((head.decks?.beat ?? 0)*score.beat*MixDeck.hz).rounded())
        let continuation = lastScore?.name == score.name && lastOrigin == origin && lastSpan?.upperBound == frame
        let start = continuation ? lastSpan?.lowerBound ?? frame : frame
        lastOrigin = origin
        lastScore = score
        lastSpan = start..<(frame+Int(pcm.frameLength))
      }
      let entry = Block(audio:pcm,ids:ids,decks:head.decks,passage:score?.name,protected:reserved,first:frame,start:beat,end:next)
      ring[(first+count)%ring.count] = entry
      count += 1
      beat = next
      frame += Int(pcm.frameLength)
    }
  }

  var info: Object? {
    lock.withLock {
      guard let oldest = ring[first] else { return nil }
      return ["oldest_beat":max(beat-128,oldest.start),"end_beat":beat,"frame":frame]
    }
  }

  var reviewBounds: Object {
    lock.withLock {
      var result: Object = [:]
      if let oldest = ring[first] {
        result["oldest_seconds"] = Double(oldest.first)/MixDeck.hz
        result["end_seconds"] = Double(frame)/MixDeck.hz
      }
      result["last_played_passage"] = lastScore?.name
      if let span = lastSpan, let score = lastScore, let origin = lastOrigin, let oldest = ring[first],
         span.upperBound > oldest.first {
        let scale = score.beat*MixDeck.hz
        result["passage_start_beat"] = Double(max(span.lowerBound,oldest.first)-origin)/scale
        result["passage_end_beat"] = Double(span.upperBound-origin)/scale
        result["passage_beat_zero_seconds"] = Double(origin)/MixDeck.hz
      }
      return result
    }
  }

  func review(start: Double?, seconds: Int) throws -> PerformanceWindow {
    guard (1...12).contains(seconds), (0...1e10).contains(start ?? 0) else { throw PlayerIssue("Check master time and length.") }
    let length = Int(MixDeck.hz)*seconds
    let (lo,selection) = try lock.withLock { () -> (Int,[Block]) in
      let lo = start.map { Int(($0*MixDeck.hz).rounded()) } ?? frame-length
      guard let oldest = ring[first], lo >= oldest.first, lo+length <= frame else {
        throw PlayerIssue("That window is outside recent presented audio. Check review_performance bounds.")
      }
      var selection = [Block]()
      for i in 0..<count {
        if let b = ring[(first+i)%ring.count], b.first < lo+length, b.first+Int(b.audio.frameLength) > lo {
          selection.append(b)
        }
      }
      return (lo,selection)
    }
    let result = try PerformanceWindow.buffer(frames:length)
    var moments = [PerformanceMoment](), ids = Set<String>()
    for b in selection {
      guard !b.protected, let src = b.audio.floatChannelData, let dst = result.floatChannelData else {
        throw PlayerIssue("Choose an interval outside protected music.")
      }
      ids.formUnion(b.ids)
      let i = max(0,lo-b.first), offset = max(0,b.first-lo)
      let n = min(Int(b.audio.frameLength)-i,length-offset)
      for c in 0...1 { dst[c].advanced(by:offset).update(from:src[c].advanced(by:i),count:n) }
      let time = Double(lo+offset)/MixDeck.hz
      if moments.isEmpty || time-moments.last!.time >= 0.45 || moments.last?.ids != b.ids || moments.last?.passage != b.passage {
        moments.append(PerformanceMoment(time,b.ids,b.decks,b.passage))
      }
    }
    return PerformanceWindow(pcm:result,start:Double(lo)/MixDeck.hz,ids:ids.sorted(),moments:moments)
  }

  func capture(_ name: String, at start: Double, beats: Double) throws -> RadioSample {
    let label = name.trimmingCharacters(in:.whitespacesAndNewlines)
    guard (1...40).contains(label.count), !label.contains(where:{ $0.isNewline }),
          start.isFinite, beats.isFinite, beats > 0, beats <= 40 else {
      throw PlayerIssue("Supply name, master_beat and beats for a cut of 0.02–8 seconds.")
    }
    let end = start+beats
    let blocks = try lock.withLock { () throws -> [Block] in
      guard let oldest = ring[first], start >= max(beat-128,oldest.start), end <= beat+0.000001 else {
        throw PlayerIssue("That interval is outside the recent master. Check sample_bank for current beat bounds.")
      }
      var selection = [Block]()
      for i in 0..<count {
        if let b = ring[(first+i)%ring.count], b.start < end && start < b.end { selection.append(b) }
      }
      return selection
    }
    guard let a = blocks.first, let b = blocks.last, let lead = a.ids.first else {
      throw PlayerIssue("No presented audio at this position.")
    }
    let offset = a.first+a.offset(start)
    let n = b.first+b.offset(end)-offset
    let seconds = Double(n)/MixDeck.hz
    guard (0.02...8).contains(seconds) else { throw PlayerIssue("Choose 0.02–8 seconds of master audio.") }
    var ids = Set<String>(), frames = [SIMD2<Float>]()
    frames.reserveCapacity(n)
    var peak: Float = 0
    for block in blocks {
      try Task.checkCancellation()
      guard !block.protected else { throw PlayerIssue("Choose an interval outside protected music.") }
      ids.formUnion(block.ids)
      guard let data = block.audio.floatChannelData else { throw PlayerIssue("Missing master audio.") }
      for i in block.offset(start)..<block.offset(end) {
        let x = SIMD2(data[0][i],data[1][i])
        guard x.x.isFinite, x.y.isFinite else { throw PlayerIssue("Invalid signal in master.") }
        frames.append(x)
        peak = max(peak,abs(x.x),abs(x.y))
      }
    }
    guard frames.count == n, peak > 0.00001 else { throw PlayerIssue("Silent or incomplete master cut.") }
    let cut = RadioSampleBank.Cut(key:"m-"+UUID().uuidString.prefix(10),name:label,id:lead,stem:nil,
      start_seconds:Double(offset)/MixDeck.hz,seconds:seconds,modified:nil,size:nil,title:"Master mix",
      artist:RadioIdentity.title,masterIDs:ids.sorted())
    return RadioSample(cut:cut,frames:frames,peak:peak,duration:seconds)
  }
}
