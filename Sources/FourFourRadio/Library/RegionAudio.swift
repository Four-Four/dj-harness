import AVFoundation
import RadioBackend

// Use the same fourth-order Butterworth low-pass on the recording and
// each rehearsal channel. A loud midrange note must not count as bass.
struct LowBand {
  private struct Section {
    let b0, a1, a2: Float
    var u = SIMD2<Float>.zero, v = SIMD2<Float>.zero
    init(_ t: Double, q: Double) {
      let scale = 1/(1+t/q+t*t)
      b0 = Float(t*t*scale)
      a1 = Float(2*(t*t-1)*scale)
      a2 = Float((1-t/q+t*t)*scale)
    }

    mutating func sample(_ x: SIMD2<Float>) -> SIMD2<Float> {
      let input = x*b0
      let y = input+u
      u = input*2 - y*a1 + v
      v = input - y*a2
      return y
    }
  }
  private var first, second: Section
  init(rate: Double) {
    let t = tan(.pi*130/rate)
    first = Section(t,q:0.5411961)
    second = Section(t,q:1.306563)
  }

  mutating func sample(_ x: SIMD2<Float>) -> SIMD2<Float> {
    second.sample(first.sample(x))
  }
}

/// Measurements use source seconds. No waveform or file path leaves the Mac.
struct RegionAudio {
  struct Bin {
    let power, low: Double
    let attack: Bool
    let pitch: Int?
    var notes: UInt16 = 0
    var onset: Double?
  }
  let start: Double
  let bins: [Bin]
  static let step = 0.1
  static func db(_ power: Double) -> Double { max(-100,(100*log10(max(power,1e-10))).rounded()/10) }
  func slice(_ a: Double, _ b: Double) -> ArraySlice<Bin> {
    let lo = min(bins.count,max(0,Int(((a-start)/Self.step).rounded())))
    let hi = min(bins.count,max(lo,Int(((b-start)/Self.step).rounded())))
    return bins[lo..<hi]
  }

  static func levels(_ bins: ArraySlice<Bin>) -> (rms:Double,low:Double) {
    let count = Double(max(1,bins.count))
    return (db(bins.reduce(0) { $0+$1.power }/count), db(bins.reduce(0) { $0+$1.low }/count))
  }

  // Estimate pitch classes for the passage index. Several bins vote on
  // a possible triad. They cannot identify a key or transcribe a chord.
  private struct Spectrum {
    let decimation: Int
    let coefficients: [SIMD4<Double>]
    var window = [Double]()
    var data = [Double]()

    init(rate: Double) {
      let step = max(1,Int(rate/4000))
      decimation = step
      // Each lane runs an independent Goertzel filter. The last group
      // contains one padding lane after MIDI note 83.
      coefficients = stride(from:45,through:83,by:4).map { first in
        var group = SIMD4<Double>.zero
        for lane in 0..<4 {
          let hz = 440*pow(2.0,Double(first+lane-69)/12)
          group[lane] = 2*cos(2 * .pi * hz * Double(step)/rate)
        }
        return group
      }
    }

    mutating func pitch(_ x: UnsafePointer<Float>, count: Int) -> (Int,UInt16)? {
      let n = count/decimation
      guard n > 200 else { return nil }
      // Reuse the window and scratch space until the final partial bin.
      if window.count != n {
        window = (0..<n).map { 0.5-0.5*cos(2 * .pi * Double($0)/Double(n)) }
        data = [Double](repeating:0,count:n)
      }
      var energy = 0.0
      for i in 0..<n {
        var sum: Float = 0
        for k in 0..<decimation { sum += x[i*decimation+k] }
        let value = Double(sum)/Double(decimation) * window[i]
        data[i] = value
        energy += value*value
      }
      guard energy > 0.00001*Double(n) else { return nil }
      var classes = SIMD16<Double>.zero
      var peak = 0.0, note = 0
      for (group,coef) in coefficients.enumerated() {
        var a = SIMD4<Double>.zero, b = SIMD4<Double>.zero
        for value in data {
          let next = SIMD4(repeating:value) + coef*a - b
          b = a
          a = next
        }
        let power = a*a+b*b-coef*a*b
        for lane in 0..<4 {
          let midi = 45+4*group+lane
          guard midi <= 83 else { break }
          classes[midi%12] = max(classes[midi%12],power[lane])
          if power[lane] > peak { peak = power[lane]; note = midi%12 }
        }
      }
      guard peak > energy*Double(n)*0.035 else { return nil }
      var notes: UInt16 = 0
      for i in 0..<12 where classes[i] >= peak*0.24 { notes |= 1 << i }
      return (note,notes)
    }
  }

  init(_ file: PCMReader, start: Double, end: Double, tonal: Bool = false) throws {
    self.start = start
    let format = file.processingFormat, rate = format.sampleRate
    let width = Int((rate*Self.step).rounded())
    let offset = Int64((start*rate).rounded()), stop = min(file.length,Int64((end*rate).rounded()))
    guard offset >= 0, stop > offset, stop-offset <= Int64(rate*400),
          let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:UInt32(width*10)) else {
      throw PlayerIssue("Choose a shorter region within the recording.")
    }
    var spectrum = tonal ? Spectrum(rate:rate) : nil
    var rows = [Bin](), pos = offset
    var prev = 0.0, filter = LowBand(rate:rate)
    while pos < stop {
      try Task.checkCancellation()
      try file.readExcerpt(from:pos,into:buffer)
      guard let x = buffer.floatChannelData, buffer.frameLength > 0 else {
        throw PlayerIssue("Incomplete region in this file.")
      }
      let count = min(Int(stop-pos),Int(buffer.frameLength))
      let l = x[0], r = x[format.channelCount > 1 ? 1 : 0]
      for j in stride(from:0,to:count,by:width) {
        let length = min(width,count-j)
        var energy: Float = 0, low: Float = 0
        var onset: Double?
        for k in stride(from:j,to:j+length,by:max(1,width/5)) {
          let upper = min(k+max(1,width/5),j+length)
          var block: Float = 0
          for i in k..<upper {
            let s = SIMD2(l[i],r[i])
            let bass = filter.sample(s)
            low += (bass*bass).sum()
            block += (s*s).sum()
          }
          let power = Double(block)/Double(2*(upper-k))
          if onset == nil, power > max(0.0001,prev*4) { onset = Double(pos+Int64(k))/rate }
          prev = power
          energy += block
        }
        let scale = Double(length*2)
        guard energy.isFinite, low.isFinite else { throw PlayerIssue("Invalid samples in region.") }
        let tone = spectrum?.pitch(l.advanced(by:j),count:length)
        rows.append(Bin(power:Double(energy)/scale,low:Double(low)/scale,attack:onset != nil,
                        pitch:tone?.0,notes:tone?.1 ?? 0,onset:onset))
      }
      pos += Int64(count)
    }
    bins = rows
  }

  // Use a gate relative to the stem's sustained level as well as an
  // absolute floor. A separated stem can contain leakage or backing vocals.
  var vocalSpans: [Range<Double>] {
    let floor = max(0.00001,(bins.map(\.power).max() ?? 0)*0.003)
    var ranges = [Range<Double>](), began: Int?
    for i in 0...bins.count {
      if i < bins.count, bins[i].power >= floor {
        if began == nil { began = i }
      } else if let first = began {
        if i-first >= 2 { ranges.append((start+Double(first)*Self.step)..<(start+Double(i)*Self.step)) }
        began = nil
      }
    }
    return ranges
  }
}

struct RegionVoices {
  let spans: [Range<Double>]
  let source: String
  func seconds(_ start: Double, _ end: Double) -> Double {
    spans.reduce(0) { $0 + max(0,min(end,$1.upperBound)-max(start,$1.lowerBound)) }
  }

  static func cached(_ song: Song) throws -> Self? {
    let placement = try RadioPlacementInput(song:song,duration:song.duration,beats:BeatAnalysis.grid(for:song))
      .prepare(cachedOnly:true)
    return from(song,placement:placement)
  }

  static func from(_ song: Song, placement: RadioMixPlacement.Track?) -> Self? {
    if let spans = placement?.voiceSpans, let source = placement?.voiceSource {
      return Self(spans:spans,source:source)
    }
    guard let url = TrackInspection.recordURL(song.url,in:TrackInspection.records),
          let version = RadioAnalysisCache.FileVersion(url),
          let record = TrackInspection.analysisRecord(url,size:version.size) else { return nil }
    return TrackInspection.vocalEvidence(record,song:song)?.voices
  }
}
