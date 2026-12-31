// SPDX-License-Identifier: MIT
import Foundation

/// One buffer on the output producer. Retain only the channels in use.
/// Deck signals include local processing. The shared return is a separate tap.
final class DeckCapture: @unchecked Sendable {
  typealias Stereo = SIMD2<Float>
  let frames: Int
  let channels: [Int]
  let credits: [Int:[String]]
  private let offsets: [Int]
  private var pcm: ContiguousArray<Stereo>

  init(frames: Int, credits: [Int:[String]], shared: Bool) {
    self.frames = frames
    self.credits = credits
    let keys = Set(credits.keys).union(shared ? [6] : []).sorted()
    channels = keys
    offsets = (0...6).map { key in keys.firstIndex(of:key).map { $0*frames } ?? -1 }
    pcm = .init(repeating:.zero,count:keys.count*frames)
  }

  // A buffer has one writer, then becomes immutable before presentation.
  func add(_ signal: Stereo, deck: Int, frame: Int) {
    let base = offsets[deck]
    if base >= 0 { pcm[base+frame] += signal }
  }

  // The release blends the complete mix into the unprocessed lead.
  // Fade every other contribution, including the shared effects tail, to zero.
  func fadeToLead(deck: Int, source: Stereo, amount: Float, frame: Int) {
    for channel in channels {
      let i = offsets[channel]+frame
      let target: Stereo = channel == deck ? source : .zero
      pcm[i] += (target-pcm[i])*amount
    }
  }

  func withChannel<T>(_ deck: Int, frames count: Int, _ body: (UnsafeBufferPointer<Stereo>) throws -> T) rethrows -> T {
    let base = offsets[deck]
    return try pcm.withUnsafeBufferPointer { try body(.init(rebasing:$0[base..<(base+count)])) }
  }

  func read(_ selection: [Int], at i: Int) -> Stereo {
    var value = Stereo.zero
    for key in selection where offsets[key] >= 0 { value += pcm[offsets[key]+i] }
    return value*0.70
  }
}
