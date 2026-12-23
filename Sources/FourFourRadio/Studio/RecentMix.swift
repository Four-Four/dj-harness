import AVFoundation

/// Retain only completed master buffers. A seek can discard queued buffers
/// without ever putting them here. One clock continues across lead changes.
/// The producer adds one reference per block. The preparation job copies the
/// requested interval after releasing the lock, never on the device callback.
final class RecentMix: @unchecked Sendable {
  private struct Block {
    let audio: AVAudioPCMBuffer
    let ids: [String]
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

  func clear() {
    lock.withLock {
      while count > 0 { discardFirst() }
    }
  }

  private func discardFirst() {
    ring[first] = nil
    first = (first+1)%ring.count
    count -= 1
  }

  func append(_ pcm: AVAudioPCMBuffer, head: Playhead) {
    guard pcm.frameLength > 0, let song = head.song else { return }
    var ids = head.sourceIDs ?? [song.id]
    if !head.passage, !head.mix.isEmpty, let incoming = head.incoming { ids.append(incoming.id) }
    let span = 1.06*Double(pcm.frameLength)/MixDeck.hz
    func protected(_ source: Song?, _ time: Double) -> Bool {
      source?.mixIntent.protected.contains { $0.overlaps(time..<(time+span)) } == true
    }
    let reserved = protected(song,head.position) ||
      (!head.passage && !head.mix.isEmpty && protected(head.incoming,head.incomingPosition ?? 0))
    let rate = head.bpm ?? song.bpm ?? 120
    let bpm = (40...300).contains(rate) ? rate : 120
    lock.withLock {
      let next = beat + Double(pcm.frameLength)*bpm/(60*MixDeck.hz)
      while count > 0 && (count == ring.count || ring[first]!.end <= next-128) { discardFirst() }
      let entry = Block(audio:pcm,ids:ids,protected:reserved,first:frame,start:beat,end:next)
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
