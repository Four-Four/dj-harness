import AVFoundation
import RadioBackend

/// Private renders only. Each bin represents 100 ms of the selected window.
/// Bass and attacks are measured, vocal activity is a source-time estimate.
final class ComparisonMeter {
  private static let step = 4800
  private let start: Int
  private var low = Array(repeating:LowBand(rate:MixDeck.hz),count:6)
  private var power, bass: [SIMD8<Float>]
  private var voice: [UInt8]
  private var unknown = Set<Int>()

  init(start: Int, seconds: Int) {
    self.start = start
    power = Array(repeating:.zero,count:seconds*10)
    bass = power
    voice = Array(repeating:0,count:power.count)
  }

  func add(_ s: SIMD2<Float>, channel: Int, frame: Int) {
    let i = (frame-start)/Self.step
    guard frame >= start, i < power.count else { return }
    let x = low[channel].sample(s)
    power[i][channel] += (s*s).sum()
    bass[i][channel] += (x*x).sum()
  }

  static func output(_ pcm: AVAudioPCMBuffer) -> Object {
    let n = Int(pcm.frameLength)
    guard n > 0, let data = pcm.floatChannelData else { return [:] }
    let count = min(n/2,24000)
    var peak = Float.zero, total = 0.0, a = 0.0, b = 0.0
    for i in 0..<n {
      let x = data[0][i], y = data[1][i]
      let p = Double(x*x+y*y)/2
      total += p
      if i < count { a += p }
      if i >= n-count { b += p }
      peak = max(peak,abs(x),abs(y))
    }
    let width = Double(max(1,count))
    return ["peak_dbfs":RegionAudio.db(Double(peak*peak)),"rms_dbfs":RegionAudio.db(total/Double(n)),
            "end_minus_start_db":RegionMap.rounded(RegionAudio.db(b/width)-RegionAudio.db(a/width))]
  }

  func pair(from: Song, to: Song, plan: ScheduledMix) throws {
    let p = plan.overlap
    let end = Int((p.seconds*MixDeck.hz).rounded())
    try estimate(from,channel:1,first:0,end:end,cue:plan.exit,rate:1)
    try estimate(to,channel:2,first:0,end:end,cue:plan.entry,rate:p.rate)
    if p.loop != nil { unknown.insert(3) }
  }

  func passage(_ score: DeckPassage) throws {
    let scale = score.beat*MixDeck.hz
    for clip in score.clips {
      let p = clip.part
      if let stem = p.stem, stem != "vocals" { continue }
      let first = Int((Double(p.start)*scale).rounded()), end = Int((Double(p.end)*scale).rounded())
      if first >= start+power.count*Self.step || end <= start { continue }
      if p.sampler != nil { unknown.insert(5); continue }
      try estimate(clip.song,channel:p.deck,first:first,end:end,cue:clip.cue,rate:clip.rate,
                   cycle:p.loop_beats.map { Double($0)*scale },part:p,frames:scale,
                   vocalFile:clip.stemFiles?["vocals"] ?? (p.stem == "vocals" ? clip.source.url : nil))
    }
  }

  private func estimate(_ song: Song, channel: Int, first: Int, end: Int, cue: Double, rate: Double,
                        cycle: Double? = nil, part: PassageDraft.Part? = nil, frames: Double = 0, vocalFile: URL? = nil) throws {
    var lane = part.map { DeckStems.automation($0,stem:.vocals,frames:frames) }
    var times = [(Int,Double)]()
    for i in power.indices {
      let frame = start + i*Self.step + Self.step/2
      guard frame >= first, frame < end, power[i][channel] > Float(Self.step)*0.0002 else { continue }
      if let gain = lane?.value(at:frame).bands.w, gain < 0.05 { continue }
      let f = Double(frame-first)
      let elapsed = cycle.map { f.truncatingRemainder(dividingBy:$0) } ?? f
      times.append((i,cue+elapsed*rate/MixDeck.hz))
    }
    guard let a = times.map(\.1).min(), let b = times.map(\.1).max() else { return }
    let spans: [Range<Double>]
    if let path = vocalFile ?? StemSeparationService.radioStems(for:song.url)["vocals"],
       let reader = try? PCMReader(path),
       let original = try? PCMReader(song.url),
       abs(Double(reader.length)/reader.processingFormat.sampleRate-Double(original.length)/original.processingFormat.sampleRate) <= 0.05,
       let stem = try? RegionAudio(reader,start:max(0,a-0.15),end:b+0.15) {
      spans = stem.vocalSpans
    } else if let result = try? RegionVoices.cached(song) {
      spans = result.spans
    } else { unknown.insert(channel); return }
    try Task.checkCancellation()
    for (i,t) in times where spans.contains(where: { $0.contains(t) }) { voice[i] |= 1 << channel }
  }

  var report: Object {
    var both = 0, overlap = 0
    var firstBass: Int?, firstVoice: Int?
    for i in power.indices {
      let threshold = max(Float(Self.step)*0.0002,bass[i].max()*0.016)
      if (1...5).filter({ bass[i][$0] >= threshold }).count >= 2 {
        both += 1
        if firstBass == nil { firstBass = i }
      }
      if voice[i].nonzeroBitCount >= 2 {
        overlap += 1
        if firstVoice == nil { firstVoice = i }
      }
    }
    var data: Object = ["bass_overlap_seconds":Double(both)/10]
    if unknown.isEmpty { data["estimated_vocal_overlap_seconds"] = Double(overlap)/10 }
    else { data["vocal_unknown_channels"] = unknown.sorted() }
    func time(_ index: Int) -> Double { RegionMap.rounded(Double(start)/MixDeck.hz + Double(index)/10) }
    if let firstBass { data["first_bass_overlap_seconds"] = time(firstBass) }
    if let firstVoice { data["first_estimated_vocal_overlap_seconds"] = time(firstVoice) }
    return data
  }
}
