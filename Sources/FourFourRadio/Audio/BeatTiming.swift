import Accelerate
import AVFoundation
import CryptoKit
import RadioBackend

/// All times here refer to decoded source PCM, never the device clock. Only
/// background planners instantiate the reader. No audio is saved in the cache.
struct TimingSource: Sendable {
  let song: Song
  let beats: [Beat]
  let duration: Double
  init(_ song: Song, beats: [Beat], duration: Double) {
    self.song = song
    self.beats = beats
    self.duration = duration
  }
  init(_ deck: MixDeck) { self.init(deck.song, beats: deck.beats, duration: deck.duration) }
}

struct BeatEvidence: Codable, Sendable {
  let offsetMS: Double?
  let hits: Int
  let windows: Int
  var conflicted = false
  static let unknown = BeatEvidence(offsetMS: nil, hits: 0, windows: 0)

  /// A strong but inconsistent local pattern must veto the track-wide estimate.
  static func combine(_ parts: [Self], need: Int) -> Self {
    let values = parts.compactMap(\.offsetMS).sorted()
    let hits = parts.reduce(0) { $0 + $1.hits }
    let spread = (values.last ?? 0) - (values.first ?? 0)
    let conflict = spread > 6 || parts.contains(where: \.conflicted)
    var offset: Double?
    if !conflict, values.count >= need {
      offset = (values[values.count/2] + values[(values.count-1)/2]) / 2
    }
    return Self(offsetMS: offset, hits: hits, windows: values.count, conflicted: conflict)
  }
}

struct CueEvidence: Codable, Sendable {
  let track: BeatEvidence
  let local: BeatEvidence
  /// Distance from the candidate cue to the nearest source grid beat, in ms.
  let referenceMS: Double
  var offsetMS: Double? {
    guard !local.conflicted else { return nil }
    if let here = local.offsetMS {
      if let base = track.offsetMS, abs(base + referenceMS - here) > 9 { return nil }
      return here
    }
    guard abs(referenceMS) <= 35, let base = track.offsetMS, abs(base + referenceMS) <= 45 else { return nil }
    return base + referenceMS
  }
  var object: Object {
    var result: Object = ["local_hits":local.hits, "local_windows":local.windows,
                          "solo_windows":track.windows, "source":offsetMS == nil ? "uncertain"
                            : local.offsetMS != nil ? "region" : "track"]
    result["track_offset_ms"] = track.offsetMS
    result["region_offset_ms"] = local.offsetMS
    result["used_ms"] = offsetMS
    return result
  }
}

struct TimingReport: Codable, Sendable {
  var outgoing: CueEvidence
  var incoming: CueEvidence
  var predictedMS: Double?
  var appliedMS = 0.0
  var advanceMS = 0.0
  var exitShiftMS = 0.0
  var object: Object {
    var result: Object = ["out":outgoing.object, "in":incoming.object,
      "automatic_advance_ms":appliedMS, "dj_advance_ms":advanceMS,
      "basis":"Decoded attack estimates. Positive gap means incoming late. No speaker measurement."]
    result["before_ms"] = predictedMS
    result["expected_gap_ms"] = predictedMS.map { $0 - appliedMS - advanceMS }
    return result
  }
}

final class BeatTiming {
  private let reader: PCMReader?
  private let setup: FFTSetup
  private let rate: Double
  private let strideFrames: Int
  private let taper: [Float]
  private let bins = 104
  private let radius = 140

  init(_ url: URL? = nil) throws {
    reader = try url.map { try PCMReader($0) }
    rate = reader?.processingFormat.sampleRate ?? MixDeck.hz
    strideFrames = max(1,Int((rate / 11500).rounded()))
    let count = min(256,Int((rate / Double(strideFrames) * 0.017).rounded()))
    taper = (0..<count).map { Float(0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(count-1))) }
    guard let fft = vDSP_create_fftsetup(8, FFTRadix(kFFTRadix2)) else { throw PlayerIssue("Cannot analyse attack timing.") }
    setup = fft
  }
  deinit { vDSP_destroy_fftsetup(setup) }

  /// Fold positive spectral changes over repeated beats. The square root of
  /// magnitude keeps bright percussion visible above sustained bass. Time
  /// resolution is one millisecond. There is no file-format adjustment.
  func measure(_ times: [Double]) throws -> BeatEvidence {
    guard let reader, times.count >= 4, let first = times.first, let last = times.last,
          first >= 0, last >= first, last - first <= 32 else { return .unknown }
    let start = max(0, Int64(((first - 0.18) * rate).rounded(.down)))
    let stop = min(reader.length, Int64(((last + 0.18) * rate).rounded(.up)))
    guard stop > start, let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat,
      frameCapacity: UInt32(stop - start)) else { return .unknown }
    try Task.checkCancellation()
    try reader.readExcerpt(from: start, into: buffer)
    guard let ch = buffer.floatChannelData else { return .unknown }
    let n = Int(buffer.frameLength) / strideFrames
    let second = buffer.format.channelCount == 2 ? 1 : 0
    var mono = [Float](repeating:0,count:n)
    for i in 0..<n {
      var v: Float = 0
      for k in (i*strideFrames)..<((i+1)*strideFrames) { v += ch[0][k] + ch[second][k] }
      mono[i] = v / Float(2*strideFrames)
    }
    return try measurePCM(mono, at: times.map { $0-Double(start)/rate })
  }

  func measurePCM(_ mono: [Float], at times: [Double]) throws -> BeatEvidence {
    let n = mono.count
    let width = 2 * radius + 1
    var real = [Float](repeating:0,count:128), imag = real
    var previous = [Float](repeating:0,count:5*bins)
    var sum = [Float](repeating:0,count:width)
    var rows = [[Float]]()
    let hz = rate / Double(strideFrames)
    for t in times {
      try Task.checkCancellation()
      let center = t*hz
      if center < 0.16*hz || center + 0.16*hz >= Double(n) { continue }
      var flux = [Float](repeating:0,count:width)
      for j in 0..<(width+5) {
        let offset = Int((center + Double(j-radius-5)*hz/1000).rounded()) - taper.count/2
        for i in 0..<128 {
          let index = i*2
          real[i] = index < taper.count ? mono[offset+index]*taper[index] : 0
          imag[i] = index+1 < taper.count ? mono[offset+index+1]*taper[index+1] : 0
        }
        real.withUnsafeMutableBufferPointer { r in
          imag.withUnsafeMutableBufferPointer { im in
            var split = DSPSplitComplex(realp:r.baseAddress!,imagp:im.baseAddress!)
            vDSP_fft_zrip(setup,&split,1,8,FFTDirection(FFT_FORWARD))
          }
        }
        var rise: Float = 0
        let p = (j%5)*bins
        for k in 1..<bins {
          let v = sqrt(sqrt(real[k]*real[k] + imag[k]*imag[k]))
          rise += max(0,v-previous[p+k])
          previous[p+k] = v
        }
        if j >= 5 { flux[j-5] = rise }
      }
      let mean = flux.reduce(0,+)/Float(width)
      guard mean.isFinite, mean > 0.02 else { continue }
      for i in flux.indices { sum[i] += flux[i] }
      rows.append(flux)
    }
    guard rows.count >= 4, let peak = ((radius-55)...(radius+55)).max(by:{sum[$0]<sum[$1]}),
          sum[peak] > 2.5*sum.reduce(0,+)/Float(width) else { return .unknown }
    let hits = rows.filter { row in
      (row[(peak-6)...(peak+6)].max() ?? 0) >= 2.5*row.reduce(0,+)/Float(width)
    }.count
    guard hits >= max(4,(rows.count+2)/3) else { return .unknown }
    let strongRival = ((radius-55)...(radius+55)).contains { abs($0-peak)>15 && sum[$0]>0.90*sum[peak] }
    let ambiguous = abs(peak-radius)>45 || strongRival
    return BeatEvidence(offsetMS: ambiguous ? nil : Double(peak-radius), hits:hits,
                        windows:1, conflicted:ambiguous)
  }

  static var directory: URL { RadioAnalysisCache.forLibrary("BeatTiming-v1").directory }
  private static func key(_ source: TimingSource, in directory: URL) -> URL? {
    guard let stamp = RadioAnalysisCache.FileVersion(source.song.url),
          let data = try? JSONEncoder.sorted.encode(stamp) else { return nil }
    var hash = SHA256()
    hash.update(data: data)
    hash.update(data: Data(source.song.url.path.utf8))
    source.beats.map(\.time).withUnsafeBytes { hash.update(bufferPointer:$0) }
    let name = hash.finalize().map { String(format:"%02x",$0) }.joined()
    return directory.appendingPathComponent(name+".plist")
  }
  static func cached(_ source: TimingSource, in directory: URL = directory) -> BeatEvidence? {
    guard let url = key(source,in:directory) else { return nil }
    return RadioAnalysisCache.read(BeatEvidence.self,from:url,maxBytes:4096)
  }
  func calibration(_ source: TimingSource, in directory: URL = directory) throws -> BeatEvidence {
    let beats = source.beats
    guard beats.count >= 48 else { return .unknown }
    let url = Self.key(source,in:directory)
    if let url, let cached = RadioAnalysisCache.read(BeatEvidence.self,from:url,maxBytes:4096) { return cached }
    let length = min(32,beats.count/4)
    var parts = [BeatEvidence]()
    for fraction in [0.22,0.50,0.78] {
      let i = Int(Double(beats.count)*fraction)-length/2
      parts.append(try measure(beats[i..<(i+length)].map(\.time)))
    }
    let evidence = BeatEvidence.combine(parts,need:2)
    try Task.checkCancellation()
    if let url, url == Self.key(source,in:directory) { RadioAnalysisCache.write(evidence,to:url) }
    return evidence
  }
  func check(_ source: TimingSource, cue: Double, span: Double, count: Int,
             cache: URL = directory) throws -> CueEvidence {
    let base = try calibration(source,in:cache)
    let near = source.beats.min { abs($0.time-cue) < abs($1.time-cue) }
    let reference = ((near?.time ?? cue)-cue)*1000
    let period = span/Double(count)
    let size = min(16,count/2)
    var parts = [BeatEvidence]()
    if size >= 4 {
      let anchors = count >= 3*size ? [0,(count-size)/2,count-size] : [0,count-size]
      for i in anchors {
        let times = (i..<(i+size)).map { cue + Double($0)*period }
        parts.append(try measure(times))
      }
    }
    return CueEvidence(track:base,local:.combine(parts,need:2),referenceMS:reference)
  }
}

private extension JSONEncoder {
  static var sorted: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return encoder
  }
}
