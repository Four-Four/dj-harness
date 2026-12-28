// SPDX-License-Identifier: MIT
import Foundation

enum LoopEdge {
  /// Only during preparation. Leave a continuous waveform alone. For a
  /// discontinuity, ease the outgoing tail into the first sample over 2 ms.
  /// The attack, stereo balance of the attack and exact clock period survive.
  static func close(_ frames: inout [SIMD2<Float>]) {
    let n = frames.count
    guard n >= 8 else { return }
    let head = frames[0], tail = frames[n-1]
    let slope = (frames[1]-head+tail-frames[n-2])*0.5
    let error = head-tail-slope
    guard max(abs(error.x),abs(error.y)) > 0.0001 else { return }
    let length = min(96,n/4)
    for i in 0..<length {
      let t = Float(i)/Float(length-1)
      let weight = t*t*(3-2*t)
      let index = n-length+i
      frames[index] += (head-frames[index])*weight
    }
  }
}
