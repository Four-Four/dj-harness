import AVFoundation

/// Retain only completed master buffers. A seek can discard queued buffers
/// without ever putting them here. One clock continues across lead changes.
/// The producer adds one reference per block. The preparation job copies the
/// requested interval after releasing the lock, never on the device callback.
final class RecentMix: @unchecked Sendable {
  private struct Block {
    let audio: AVAudioPCMBuffer
    var capture: DeckCapture?
    let afterBreak: Bool
    let ids: [String]
    let lead: String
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
  let monitor = MixMonitor()
  let verification = PlaybackChecks()
  private var ring = [Block?](repeating:nil,count:2560)
  private var first = 0, count = 0, frame = 0
  private var beat = 0.0
  private var lastScore: DeckPassage?
  private var lastOrigin: Int?
  private var lastSpan: Range<Int>?
  struct PairStart {
    let reference: PlaybackReference
    let frame: Int
  }
  private var pendingPair: PairStart?
  private var continuousFrom = 0

  // Summarize completed buffers only. A scheduled part, silent pad or FX tail
  // is not evidence of layering. Channel 5 already sums its overlapping pads.
  private struct LayerUse {
    let id: String
    let play: UUID?
    var played = 0, overlap = 0, extra = 0, between = 0, sampler = 0
    var untouched = 0, streak = 0, longest = 0, loops = 0, isolated = 0, effects = 0
    var lanes = SIMD4<Int>(repeating:0)

    mutating func solo(_ plain: Bool, _ frames: Int) {
      streak = plain ? streak+frames : 0
      if plain { untouched += frames; longest = max(longest,streak) }
    }

    mutating func add(_ decks: DeckMonitor?, frames: Int) {
      played += frames
      guard let decks else { solo(true,frames); return }
      var leads = 0, layer = false
      var loop = false, stem = false, fx = false, adjusted = false
      var changed = SIMD4<Int>(repeating:0)
      for channel in decks.channels where channel.active && (channel.summedPeak ?? channel.peak) > 0.01 {
        if channel.role == .layer {
          layer = true
          if channel.id == 5 { sampler += frames }
        } else {
          leads += 1
        }
        if channel.loop != nil { loop = true }
        if channel.stem != nil { stem = true }
        if abs(channel.filter) > 0.01 || channel.echo+channel.reverb > 0.01 || channel.reduction >= 0.5 { fx = true }
        if channel.bands.min() < 0.99 || channel.bands.max() > 1.01 ||
           abs((channel.gain ?? 1)-1) > 0.01 { adjusted = true }
        if let levels = channel.stemLevels {
          for i in 0..<4 {
            let wet = levels.echo[i]+levels.room[i] > 0.01
            if wet { fx = true }
            if wet || levels.gains[i] < 0.99 { changed[i] = frames }
          }
        }
      }
      lanes &+= changed
      if loop { loops += frames }
      if stem { isolated += frames }
      if fx { effects += frames }
      solo(leads == 1 && !layer && !loop && !stem && !fx && !adjusted && changed == .zero,frames)
      if leads >= 2 { overlap += frames }
      if layer && leads > 0 {
        extra += frames
        if leads == 1 { between += frames }
      }
    }

    var info: Object {
      func seconds(_ frames: Int) -> Double { (Double(frames)*10/MixDeck.hz).rounded()/10 }
      var row: Object = ["lead":id,"played_s":seconds(played),"overlap_s":seconds(overlap),
              "untouched_s":seconds(untouched),"longest_untouched_s":seconds(longest),
              "layer_s":seconds(extra),"layer_outside_overlap_s":seconds(between),"sampler_s":seconds(sampler)]
      if isolated > 0 { row["isolated_stem_s"] = seconds(isolated) }
      if effects > 0 { row["fx_s"] = seconds(effects) }
      if loops > 0 { row["loop_s"] = seconds(loops) }
      if lanes != .zero {
        var parts = [String:Double]()
        for (i,lane) in StemLane.allCases.enumerated() where lanes[i] > 0 {
          parts[lane.rawValue] = seconds(lanes[i])
        }
        row["stem_moves_s"] = parts
      }
      return row
    }
  }
  private var layers = [LayerUse]()
  var recentLayers: [Object] { lock.withLock { layers }.map(\.info) }

  // A seek can land back in the same record. Do not splice a pre-seek
  // reference onto the next output, even if the track IDs still agree.
  func interrupt() {
    lock.withLock {
      continuousFrom = frame
      layers.removeAll(keepingCapacity:true)
      monitor.reset()
      pendingPair = nil
      lastSpan = nil
    }
  }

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
      layers.removeAll(keepingCapacity:true)
      monitor.reset()
      verification.reset()
      pendingPair = nil
      continuousFrom = frame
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

  func append(_ pcm: AVAudioPCMBuffer, head: Playhead, score: DeckPassage? = nil,
              references: [PlaybackReference] = [], pair: PairStart? = nil, capture: DeckCapture? = nil) {
    guard pcm.frameLength > 0, let song = head.song else { return }
    let (ids,reserved) = head.presentedSources(frames:Int(pcm.frameLength))
    let rate = head.bpm ?? song.bpm ?? 120
    let bpm = (40...300).contains(rate) ? rate : 120
    lock.withLock {
      if !reserved {
        if layers.last?.id != song.id || layers.last?.play != head.playID {
          if layers.count == 3 { layers.removeFirst() }
          layers.append(LayerUse(id:song.id,play:head.playID))
        }
        layers[layers.count-1].add(head.decks,frames:Int(pcm.frameLength))
      }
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
      // Up to 256 presented buffers of deck audio, at most 48 MiB
      // for five stereo channels and the shared return at 4096 frames.
      if count >= 256 { ring[(first+count-256)%ring.count]?.capture = nil }
      let taps = reserved || capture?.frames != Int(pcm.frameLength) ? nil : capture
      let entry = Block(audio:pcm,capture:taps,afterBreak:frame == continuousFrom,ids:ids,lead:song.id,decks:head.decks,passage:score?.name,protected:reserved,first:frame,start:beat,end:next)
      ring[(first+count)%ring.count] = entry
      count += 1
      beat = next
      let old = frame
      frame += Int(pcm.frameLength)
      if !references.isEmpty, let score, let origin = lastOrigin, let span = lastSpan {
        for ref in references where ref.id == score.name && origin+ref.start >= span.lowerBound &&
          origin+ref.end <= span.upperBound && origin+ref.end > old {
          verification.submit(ref,at:origin+ref.start,in:self)
        }
      }
      // Convert the offset within the block into a position on the completed
      // master. Windows can start before the overlap or end on the new lead.
      if let pair {
        let lo = old + pair.frame + pair.reference.start
        pendingPair = lo >= continuousFrom ? PairStart(reference:pair.reference,frame:lo) : nil
      }
      if let window = pendingPair, let tracks = window.reference.pair {
        if score != nil || (song.id != tracks.from && song.id != tracks.to) {
          pendingPair = nil
        } else if window.frame + Int(window.reference.pcm.frameLength) <= frame {
          verification.submit(window.reference,at:window.frame,in:self)
          pendingPair = nil
        }
      }
      // Use the master clock so the cadence does not depend on device block size.
      if frame >= 192000, frame/96000 != old/96000 {
        monitor.submit(end:(frame/96000)*96000,bpm:bpm,mix:self)
      }
    }
  }

  var info: Object? {
    lock.withLock {
      guard let oldest = ring[first] else { return nil }
      var result: Object = ["oldest_beat":max(beat-128,oldest.start),"end_beat":beat,"frame":frame]
      var ranges = [Object](), end: Double?, start = 0.0, channels = Set<Int>()
      func finish() {
        if let end { ranges.append(["start":max(start,beat-128),"end":end,"channels":channels.sorted()]) }
      }
      for i in (max(0,count-256)..<count).reversed() {
        guard let b = ring[(first+i)%ring.count], let taps = b.capture else {
          finish()
          if ranges.count == 4 { break }
          end = nil
          channels.removeAll(keepingCapacity:true)
          continue
        }
        start = b.start
        end = end ?? b.end
        channels.formUnion(taps.channels)
        if b.afterBreak {
          finish()
          if ranges.count == 4 { break }
          end = nil
          channels.removeAll(keepingCapacity:true)
        }
      }
      if ranges.count < 4 { finish() }
      if !ranges.isEmpty { result["channel_ranges"] = ranges }
      return result
    }
  }

  var seconds: Double { lock.withLock { Double(frame)/MixDeck.hz } }
  func checks(limit: Int) -> [Object] {
    let now = seconds
    return monitor.recent.filter { now-$0.start <= 22 && !$0.cues.isEmpty }.suffix(limit).map(\.summary)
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
      guard !b.afterBreak || b.first <= lo else { throw PlayerIssue("Choose a window on one side of the seek.") }
      guard !b.protected, let src = b.audio.floatChannelData, let dst = result.floatChannelData else {
        throw PlayerIssue("Choose an interval outside protected music.")
      }
      ids.formUnion(b.ids)
      let i = max(0,lo-b.first), offset = max(0,b.first-lo)
      let n = min(Int(b.audio.frameLength)-i,length-offset)
      for c in 0...1 { dst[c].advanced(by:offset).update(from:src[c].advanced(by:i),count:n) }
      let time = Double(lo+offset)/MixDeck.hz
      if moments.isEmpty || time-moments.last!.time >= 0.45 || moments.last?.ids != b.ids || moments.last?.passage != b.passage || moments.last?.lead != b.lead {
        moments.append(PerformanceMoment(time,b.ids,b.decks,b.passage,lead:b.lead))
      }
    }
    return PerformanceWindow(pcm:result,start:Double(lo)/MixDeck.hz,ids:ids.sorted(),moments:moments)
  }

  func capture(_ name: String, at start: Double, beats: Double, channels: [Int]? = nil) throws -> RadioSample {
    if let channels {
      guard (1...6).contains(channels.count), Set(channels).count == channels.count,
            channels.allSatisfy({ (1...6).contains($0) }) else {
        throw PlayerIssue("Choose distinct decks 1–5 or shared return 6.")
      }
    }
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
      guard !block.afterBreak || block.first <= offset else { throw PlayerIssue("Choose a cut on one side of the seek.") }
      if let channels {
        guard let tap = block.capture else {
          throw PlayerIssue("Select a continuous interval inside a recent channel range.")
        }
        for channel in channels { ids.formUnion(tap.credits[channel] ?? []) }
        if channels.contains(6) { ids.formUnion(block.ids) }
      } else { ids.formUnion(block.ids) }
      guard let data = block.audio.floatChannelData else { throw PlayerIssue("Missing master audio.") }
      for i in block.offset(start)..<block.offset(end) {
        let x: SIMD2<Float>
        if let channels {
          guard let taps = block.capture else { throw PlayerIssue("Select an interval within a recent channel range.") }
          x = taps.read(channels,at:i)
        } else { x = SIMD2(data[0][i],data[1][i]) }
        guard x.x.isFinite, x.y.isFinite else { throw PlayerIssue("Invalid signal in master.") }
        frames.append(x)
        peak = max(peak,abs(x.x),abs(x.y))
      }
    }
    guard frames.count == n, peak > 0.00001 else { throw PlayerIssue("Silent or incomplete master cut.") }
    if let channels {
      let present = Set(blocks.flatMap { $0.capture?.channels ?? [] })
      guard Set(channels).isSubset(of:present) else { throw PlayerIssue("A requested channel was absent in that interval.") }
      if peak > 1 {
        for i in frames.indices { frames[i] *= 1/peak }
        peak = 1
      }
    }
    let title = channels?.map { $0 == 6 ? "Shared return" : "Deck " + String($0) }.joined(separator:" + ")
    let cut = RadioSampleBank.Cut(key:"m-"+UUID().uuidString.prefix(10),name:label,id:lead,stem:nil,
      start_seconds:Double(offset)/MixDeck.hz,seconds:seconds,modified:nil,size:nil,title:title ?? "Master mix",
      artist:RadioIdentity.title,masterIDs:ids.sorted(),
      captureStage:channels == nil ? "master_post_limiter" : "channels_pre_limiter",sourceBeats:beats)
    return RadioSample(cut:cut,frames:frames,peak:peak,duration:seconds)
  }
}
