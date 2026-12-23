import Foundation

extension RadioSample {
  /// Report the played timing relative to the exact trim. A quiet pickup
  /// remains a pickup. The caller supplies tempo and the cut's beat origin.
  func groove(bpm: Double) throws -> [SamplePattern.Hit] {
    guard (40...300).contains(bpm) else { throw PlayerIssue("Use the source tempo in BPM, 40–300.") }
    let hop = 96 // two milliseconds at 48 kHz
    let beatFrames = MixDeck.hz*60/bpm
    let count = frames.count/hop
    var contour = [Float]()
    var low = SIMD2<Float>.zero
    var baseline = SIMD2<Float>.zero
    for n in 0..<count {
      var peaks = SIMD2<Float>.zero
      for j in 0..<hop {
        let x = frames[n*hop+j]
        low += (x-low)*0.075
        let high = x-low
        peaks.x = max(peaks.x,abs(low.x),abs(low.y))
        peaks.y = max(peaks.y,abs(high.x),abs(high.y))
      }
      let rise = peaks-baseline*1.25
      contour.append(max(0,rise.x)+max(0,rise.y))
      baseline.x += (peaks.x-baseline.x)*(peaks.x > baseline.x ? 0.28 : 0.035)
      baseline.y += (peaks.y-baseline.y)*(peaks.y > baseline.y ? 0.28 : 0.035)
    }
    let peak = contour.max() ?? 0
    guard peak > 0.001 else { return [] }
    var attacks = [Int]()
    for i in contour.indices where contour[i] >= max(0.001,peak*0.09) {
      if let last = attacks.last, i-last < 20 {
        if contour[i] > contour[last] { attacks[attacks.count-1] = i }
      } else { attacks.append(i) }
    }
    return attacks.prefix(64).map { attack in
      var onset = attack
      while onset > max(0,attack-6), contour[onset-1] > contour[attack]*0.12 { onset -= 1 }
      let beat = (Double(onset*hop)*10000/beatFrames).rounded()/10000
      let strength = (sqrt(contour[attack]/peak)*100).rounded()/100
      return SamplePattern.Hit(beat:beat,velocity:strength)
    }
  }
}
