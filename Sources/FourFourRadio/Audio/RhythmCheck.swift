// SPDX-License-Identifier: MIT
import AVFoundation

/// A quiet drum stem can still tell us where the rest of the band played.
/// Compare the source pulses before channel automation. Never correct timing
/// or infer that either kick actually reached the speakers from this alone.
struct RhythmCheck: Sendable {
  let decks: [Int]
  let range: Range<Int>
  let lanes: [String]
  var offsets = [(beat: Int, gap: Int)]()

  var listenBeat: Int { offsets.max { $0.gap < $1.gap }?.beat ?? range.lowerBound + range.count/2 }

  var info: Object {
    var result: Object = ["decks":decks, "start":range.lowerBound, "end":range.upperBound, "inspect_beat":listenBeat]
    if !lanes.isEmpty { result["both_open_before_filter_or_duck"] = lanes }
    if !offsets.isEmpty {
      result["source_pulses"] = offsets.map { ["beat":$0.beat,"gap_ms":$0.gap] }
      result["check"] = "Original rhythmic pulses differ even if a drum stem is muted. Check the backing here. Shorten or move the overlap, change the source or use a free transition."
    }
    return result
  }

  /// Look across the whole beat, including attacks outside the small window
  /// used to fine-tune cues. Folding circularly keeps early and late hits
  /// together near zero. Inconclusive or syncopated passages stay unscored.
  static func pulse(_ file: URL, cue: Double, period: Double, beats: Int) throws -> Double? {
    guard (0.25...1.5).contains(period), (4...8).contains(beats), cue >= 0 else { return nil }
    let reader = try PCMReader(file)
    let hz = reader.processingFormat.sampleRate
    let first = Int64((cue*hz).rounded())
    let span = Int((period*Double(beats)*hz).rounded())
    guard first < reader.length, Int64(span) <= reader.length-first,
          let pcm = AVAudioPCMBuffer(pcmFormat:reader.processingFormat,frameCapacity:AVAudioFrameCount(span))
    else { return nil }
    try reader.readExcerpt(from:first,into:pcm)
    guard Int(pcm.frameLength) == span, let ch = pcm.floatChannelData else { return nil }
    let right = ch[pcm.format.channelCount == 1 ? 0 : 1]
    let width = max(1,Int((hz*0.002).rounded()))
    let alpha = Float(1-exp(-2*Double.pi*130/hz))
    var low = SIMD2<Float>.zero
    var bins = [Float](repeating:0,count:span/width)
    for k in bins.indices {
      if k % 256 == 0 { try Task.checkCancellation() }
      var power: Float = 0
      for j in k*width..<(k+1)*width {
        low += (SIMD2(ch[0][j],right[j])-low)*alpha
        power += (low*low).sum()
      }
      bins[k] = power/Float(2*width)
    }
    let step = period*hz/Double(width)
    var strongest = Array(repeating:Float.zero,count:beats)
    var phases = [Double](repeating:0,count:beats)
    // Compare a 12 ms attack against the preceding 24 ms. Assign near-zero
    // attacks to the nearest beat to avoid counting one transient twice.
    for k in 12..<(bins.count-6) {
      let before = bins[(k-12)..<k].reduce(0,+)/12
      let after = bins[k..<(k+6)].reduce(0,+)/6
      let pos = Double(k)/step
      let i = Int(pos.rounded())
      let rise = after - 4*before
      if i < beats, rise > strongest[i] {
        strongest[i] = rise
        phases[i] = pos-Double(i)
      }
    }
    let floor = max(0.00025,(strongest.max() ?? 0)*0.08)
    let hits = phases.indices.filter { strongest[$0] >= floor }.map { phases[$0] }
    var best = [Double]()
    for anchor in hits {
      let group = hits.map { $0-($0-anchor).rounded() }.filter { abs($0-anchor)*period <= 0.035 }
      if group.count > best.count { best = group }
    }
    guard best.count >= (3*beats+3)/4 else { return nil }
    return best.sorted()[best.count/2]
  }
}

extension DeckPassage {
  /// Called during offline resolution. Scan the score at each beat, then
  /// decode bounded excerpts only where two independent rhythms can interact.
  func inspectRhythm() throws -> [RhythmCheck] {
    let indices = clips.indices.filter {
      let p = clips[$0].part
      return p.sampler == nil && p.sync != false && (p.stem == nil || p.stem == "drums" || p.stem == "bass")
    }
    guard indices.count > 1 else { return [] }
    let frames = beat*MixDeck.hz
    var levels = [[SIMD2<Float>]](repeating:[],count:clips.count)
    for i in indices {
      let p = clips[i].part
      var mix = PassageAutomation(p,frames:frames)
      var drums = DeckStems.automation(p,stem:.drums,frames:frames)
      var bass = DeckStems.automation(p,stem:.bass,frames:frames)
      levels[i] = (p.start..<p.end).map { t in
        let frame = Int(((Double(t)+0.5)*frames).rounded())
        let bands = mix.value(at:frame).bands
        let d = p.stem == "bass" ? 0 : drums.value(at:frame).bands.w
        let b = p.stem == "drums" ? 0 : bass.value(at:frame).bands.w
        return SIMD2(d,b)*(bands.w*bands.x)
      }
    }
    // Measure the whole overlap independently of which lanes are open.
    // A drum handover can split a long overlap into several short ramps.
    struct Span {
      let i,j: Int
      let range: Range<Int>
    }
    var probes = [Span]()
    var routes = [RhythmCheck]()
    for (n,i) in indices.enumerated() {
      let a = clips[i].part
      for j in indices.dropFirst(n+1) {
        let b = clips[j].part
        let start = max(a.start,b.start), end = min(a.end,b.end)
        guard end-start >= 4 else { continue }
        var rhythmStart = start, drumStart = start, bassStart = start
        let decks = [a.deck,b.deck]
        for t in start...end {
          let x = t == end ? .zero : levels[i][t-a.start]
          let y = t == end ? .zero : levels[j][t-b.start]
          if min(x.x,y.x) < 0.4 {
            if t-drumStart >= 4 { routes.append(.init(decks:decks,range:drumStart..<t,lanes:["drums"])) }
            drumStart = t+1
          }
          if min(x.y,y.y) < 0.4 {
            if t-bassStart >= 4 { routes.append(.init(decks:decks,range:bassStart..<t,lanes:["bass"])) }
            bassStart = t+1
          }
          if min(max(x.x,x.y),max(y.x,y.y)) < 0.30 || max(x.x,y.x) < 0.30 {
            if t-rhythmStart >= 8, a.stem != "bass", b.stem != "bass" {
              probes.append(Span(i:i,j:j,range:rhythmStart..<t))
            }
            rhythmStart = t+1
          }
        }
      }
    }
    var results = [RhythmCheck]()
    // Cap the audio reads even for a six-minute, 24-part draft.
    for span in probes.sorted(by:{ $0.range.count > $1.range.count }).prefix(4) {
      let pair = [clips[span.i],clips[span.j]]
      let range = span.range
      var check = RhythmCheck(decks:pair.map { $0.part.deck },range:range,lanes:[])
      let starts = range.count >= 16 ? [range.lowerBound,range.upperBound-8] : [range.lowerBound]
      for start in starts {
        try Task.checkCancellation()
        let phase = pair.compactMap { clip -> Double? in
          let p = clip.part
          let length = p.loop_beats ?? (p.end-p.start)
          let count = min(length,8)
          let index = min((start-p.start)%length,length-count)
          let period = beat*clip.rate
          let file = clip.stemFiles?["drums"] ?? clip.source.url
          return try? RhythmCheck.pulse(file,cue:clip.cue+Double(index)*period,period:period,beats:count)
        }
        try Task.checkCancellation()
        guard phase.count == 2 else { continue }
        let delta = phase[0]-phase[1]
        let gap = Int((abs(delta-delta.rounded())*beat*1000).rounded())
        if gap >= 70 { check.offsets.append((start,gap)) }
      }
      if !check.offsets.isEmpty { results.append(check) }
    }
    return Array((results + routes.sorted { $0.range.count > $1.range.count }).prefix(6))
  }
}
