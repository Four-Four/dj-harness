import Foundation

/// Renders once per distinct sampler articulation during passage preparation.
struct SampleStretch: Hashable {
  typealias Frame = SIMD2<Float>
  let frames, pitch: Int
  let voice: Bool

  func validate(sourceFrames: Int) throws {
    let ratio = Double(frames)/Double(sourceFrames)
    guard (0.4999...2.0001).contains(ratio), (-12...12).contains(pitch) else {
      throw PlayerIssue("Fit the complete cut to 0.5–2× its length. Use gate for a shorter trigger.")
    }
  }

  func render(_ source: [Frame], read: (Double) -> Frame) throws -> [Frame] {
    try validate(sourceFrames:source.count)
    let ratio = Double(frames)/Double(source.count)
    if frames == source.count && pitch == 0 { return source }
    let speed = pow(2,Double(pitch)/12)
    if voice && pitch != 0 {
      let result = try vocal(source,speed:speed,ratio:ratio)
      // A nearly pure fundamental can cancel when overlapping adjacent
      // cycles at an octave. With no usable harmonics use the tonal path.
      let input = source.reduce(0.0) { $0 + Double(($1*$1).sum()) }
      let output = result.reduce(0.0) { $0 + Double(($1*$1).sum()) }
      if output >= input*ratio*0.05 { return result }
    }
    // Resample with the same anti-aliasing kernel as a normal pitched hit.
    // The overlap-add stage then adjusts duration independently of pitch.
    var pitched = [Frame]()
    for i in 0..<Int(ceil(Double(source.count)/speed)) {
      if i%4096 == 0 { try Task.checkCancellation() }
      pitched.append(read(min(Double(source.count-1),Double(i)*speed)))
    }
    if pitched.count == frames { return pitched }
    let stretch = TimeStretch(), rate = Double(pitched.count)/Double(frames)
    var result = [Frame]()
    result.reserveCapacity(frames)
    for i in 0..<frames {
      if i%4096 == 0 { try Task.checkCancellation() }
      result.append(try stretch.sample(at:Double(i)*rate,sourceStep:1,rate:rate) { p in
        guard p >= 0, p < Double(pitched.count) else { return .zero }
        let j = Int(p)
        return pitched[j]+(pitched[min(j+1,pitched.count-1)]-pitched[j])*Float(p-Double(j))
      })
    }
    return result
  }

  // Estimate voicing at 8 kHz, then align natural-speed stereo grains on
  // neighbouring glottal cycles. Only their spacing changes. Unvoiced
  // consonants retain their spectrum and have no imposed pitch.
  private func period(_ x: [Float], near center: Int) -> Double? {
    let n = min(200,x.count-110)
    guard n >= 70 else { return nil }
    let first = min(x.count-n-110,max(0,center/6-n/2))
    var scores = [Double](repeating:0,count:111)
    for lag in 12...110 {
      var a: Float = 0, b: Float = 0, c: Float = 0
      for i in first..<first+n {
        a += x[i]*x[i]
        b += x[i+lag]*x[i+lag]
        c += x[i]*x[i+lag]
      }
      scores[lag] = Double(c/max(1e-8,sqrt(a*b)))
    }
    let threshold = max(0.62,(scores.max() ?? 0)*0.94)
    for k in 13..<110 where scores[k] >= threshold && scores[k] >= scores[k-1] && scores[k] > scores[k+1] {
      let d = 2*scores[k]-scores[k-1]-scores[k+1]
      return 6*(Double(k)+0.5*(scores[k+1]-scores[k-1])/max(d,1e-9))
    }
    return nil
  }

  private func vocal(_ x: [Frame],speed: Double,ratio: Double) throws -> [Frame] {
    let mono = stride(from:0,to:x.count-5,by:6).map { i -> Float in
      var s: Float = 0
      for j in i..<i+6 { s += x[j].x }
      return s/6
    }
    var out = [Frame](repeating:.zero,count:frames), weights = [Float](repeating:0,count:frames)
    var t = 0.0, anchor = 0.0, update = -1
    var period: Double?
    while t < Double(frames) {
      let pos = t/ratio
      if Int(pos) >= update {
        try Task.checkCancellation()
        period = self.period(mono,near:Int(pos))
        update = Int(pos)+480
      }
      let step = period.map { $0/speed } ?? 240
      if let period { anchor += ((pos-anchor)/period).rounded()*period }
      else { anchor = pos }
      let center = Int(t.rounded()), input = Int(anchor.rounded())
      let radius = Int(max(step,period ?? 240).rounded())
      for j in -radius...radius where center+j >= 0 && center+j < frames && input+j >= 0 && input+j < x.count {
        let w = Float(0.5+0.5*cos(.pi*Double(j)/Double(radius)))
        out[center+j] += x[input+j]*w
        weights[center+j] += w
      }
      t += step
    }
    for i in out.indices { out[i] /= max(0.001,weights[i]) }
    return out
  }
}

extension SamplePattern {
  // Resolve duration limits at composition time, before a passage can be
  // saved or scheduled. Repeated hits reuse the same rendered samples.
  func stretches(sourceFrames: Int, beat: Double) throws -> [SampleStretch?] {
    let framesPerBeat = beat*MixDeck.hz
    var distinct = Set<SampleStretch>(), total = 0
    return try steps.map { hit in
      guard hit.duration_beats != nil || hit.keep_duration == true || hit.preserve_formants == true else { return nil }
      let frames = hit.duration_beats.map { Int(($0*framesPerBeat).rounded()) } ?? sourceFrames
      let spec = SampleStretch(frames:frames,pitch:pitch(hit),voice:hit.preserve_formants == true)
      try spec.validate(sourceFrames:sourceFrames)
      if distinct.insert(spec).inserted {
        total += frames
        guard total <= 48*Int(MixDeck.hz) else {
          throw PlayerIssue("Use at most 48 seconds of distinct stretched sounds per part.")
        }
      }
      return spec
    }
  }
}
