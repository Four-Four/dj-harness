// SPDX-License-Identifier: MIT
import Foundation

/// Restrict generated one-shots at preparation time. The old voice names
/// remain decodable so a saved pattern can still be inspected and edited.
extension DrumPatch {
  static let percussion = Voice.allCases.filter { $0 != .tone && $0 != .bell }
  static var timbreError: PlayerIssue {
    PlayerIssue("That sound risks a toy-keyboard beep. Remove the lane or use a percussion or instrument cut from a record. Keep synthetic drums rhythmic and unpitched.")
  }

  func checkTimbre(_ frames: [SIMD2<Float>]) throws {
    if let voice, !Self.percussion.contains(voice) { throw Self.timbreError }
    // A sine with a fixed pitch is still a beep when labelled as a drum.
    // Check the generated audio as well as the voice name. Never apply this
    // heuristic to whole records, stems, or a mixed master.
    if Self.steadyTone(frames) { throw Self.timbreError }
  }

  func checkSteps(_ pattern: SamplePattern) throws {
    guard let voice else { return }
    guard Self.percussion.contains(voice) else { throw Self.timbreError }
    guard [.tom,.rim,.kick].contains(voice) else { return }
    let pitches = Set(pattern.steps.map(pattern.pitch))
    guard pitches.count <= 1, let shift = pitches.first, (-12...6).contains(shift) else {
      throw Self.timbreError
    }
  }

  // Look for a sustained, isolated sinusoid. Estimate frequency from
  // positive zero crossings, then measure energy in that one component.
  // Short transients, moving drum pitches and noisy hits stay available.
  static func steadyTone(_ frames: [SIMD2<Float>]) -> Bool {
    let start = min(240,frames.count/8)
    let end = min(start+3072,frames.count)
    guard end-start >= 800 else { return false }
    var crossings = [Double]()
    for i in max(1,start)..<end {
      let x = frames[i-1].x, y = frames[i].x
      if x <= 0, y > 0 { crossings.append(Double(i-1)+Double(-x/(y-x))) }
    }
    guard crossings.count >= 5, let first = crossings.first, let last = crossings.last,
          last-first >= Double(end-start)*0.65 else { return false }
    let period = (last-first)/Double(crossings.count-1)
    guard (MixDeck.hz/5000...MixDeck.hz/145).contains(period) else { return false }
    let a = Int(ceil(first)), b = Int(ceil(last))
    var sinSum = 0.0, cosSum = 0.0, energy = 0.0
    let angle = 2*Double.pi/period
    for i in a..<b {
      let x = Double(frames[i].x)
      let phase = Double(i-a)*angle
      sinSum += x*sin(phase)
      cosSum += x*cos(phase)
      energy += x*x
    }
    return energy > 1e-8 && 2*(sinSum*sinSum + cosSum*cosSum) > 0.89*Double(b-a)*energy
  }
}
