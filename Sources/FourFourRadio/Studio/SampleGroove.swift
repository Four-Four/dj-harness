// SPDX-License-Identifier: MIT
import Foundation

enum GrooveBand: String, Codable, Sendable, CaseIterable {
  case full, low, high

  static var schema: Object {
    ["type":"string","enum":allCases.map(\.rawValue),
     "description":"Follow all attacks, low pulses or bright attacks. Frequency bands can overlap."]
  }
}

struct GrooveMeasurement: Sendable {
  let span: Double
  let band: GrooveBand
  let hits: [SamplePattern.Hit]
  let detected: Int

  func selected(minimum: Float) throws -> [SamplePattern.Hit] {
    guard (0...1).contains(minimum) else { throw PlayerIssue("Use min_velocity from 0 to 1.") }
    return hits.filter { ($0.velocity ?? 1) >= minimum }
  }
}

extension RadioSample {
  /// With an exact beat crop use its stored duration in beats, even if
  /// the record's catalogue BPM differs from the tempo at this cue.
  func measureGroove(bpm: Double?, band: GrooveBand = .full) throws -> GrooveMeasurement {
    guard cut.seconds.isFinite, cut.seconds > 0, (40...300).contains(bpm ?? 120) else {
      throw PlayerIssue("Use a cut with a known length and a source tempo of 40–300 BPM.")
    }
    let stored = cut.sourceBeats ?? cut.loop.map { Double($0.beats) }
    guard var span = bpm.map({ cut.seconds*$0/60 }) ?? stored, span.isFinite, span > 0 else {
      throw PlayerIssue("Supply source bpm for a cut made in seconds, or use a beat cut.")
    }
    // Rounding a cue or its tempo must not turn an exact four-beat cut
    // into a loop just too long for a four-beat pattern.
    if let stored, let bpm, abs(stored*60/bpm-cut.seconds) <= 0.001 { span = stored }
    let tempo = span*60/cut.seconds
    guard (39.99...300.01).contains(tempo) else { throw PlayerIssue("Check the source BPM.") }
    let hop = 96 // two milliseconds at 48 kHz
    let count = frames.count/hop
    var contour = [Float]()
    contour.reserveCapacity(count)
    var low = SIMD2<Float>.zero, bass = low, smooth = low, smoothBass = low
    var baseline = SIMD2<Float>.zero
    for n in 0..<count {
      if n.isMultiple(of:128) { try Task.checkCancellation() }
      var peaks = SIMD2<Float>.zero
      for j in 0..<hop {
        let x = frames[n*hop+j]
        // Filter each channel before measuring. A mono sum can erase
        // transients in a wide stereo stem.
        switch band {
        case .full:
          low += (x-low)*0.075
          let high = x-low
          peaks.x = max(peaks.x,abs(low.x),abs(low.y))
          peaks.y = max(peaks.y,abs(high.x),abs(high.y))
        case .low:
          low += (x-low)*0.03
          bass += (low-bass)*0.03
          peaks.x = max(peaks.x,abs(bass.x),abs(bass.y))
        case .high:
          smooth += (x-smooth)*0.25
          let detail = x-smooth
          smoothBass += (detail-smoothBass)*0.25
          let high = detail-smoothBass
          peaks.y = max(peaks.y,abs(high.x),abs(high.y))
        }
      }
      let rise = peaks-baseline*1.25
      contour.append(max(0,rise.x)+max(0,rise.y))
      baseline.x += (peaks.x-baseline.x)*(peaks.x > baseline.x ? 0.28 : 0.035)
      baseline.y += (peaks.y-baseline.y)*(peaks.y > baseline.y ? 0.28 : 0.035)
    }
    let peak = contour.max() ?? 0
    var attacks = [Int]()
    for i in contour.indices where contour[i] >= max(0.001,peak*0.09) {
      if let last = attacks.last, i-last < 20 {
        if contour[i] > contour[last] { attacks[attacks.count-1] = i }
      } else { attacks.append(i) }
    }
    let detected = attacks.count
    // The sequencer accepts 64 hits. Preserve strong accents near the
    // end of a dense phrase instead of dropping everything after hit 64.
    if detected > 64 {
      attacks = Array(attacks.sorted {
        contour[$0] == contour[$1] ? $0 < $1 : contour[$0] > contour[$1]
      }.prefix(64)).sorted()
    }
    let hits = attacks.map { attack in
      var onset = attack
      while onset > max(0,attack-6), contour[onset-1] > contour[attack]*0.12 { onset -= 1 }
      let beat = (Double(onset*hop)*tempo*10000/(MixDeck.hz*60)).rounded()/10000
      let strength = (sqrt(contour[attack]/peak)*100).rounded()/100
      return SamplePattern.Hit(beat:beat,velocity:strength)
    }
    return GrooveMeasurement(span:span,band:band,hits:hits,detected:detected)
  }
}
