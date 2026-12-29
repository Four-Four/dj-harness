// SPDX-License-Identifier: MIT
import Foundation

/// Only an observation on the producer queue may renew the deck identities.
/// A redirect or seek permanently invalidates this turn's authority.
final class PassageAccess: @unchecked Sendable {
  private let lock = NSLock()
  private var origin: PassageOrigin?
  init(_ initial: PassageOrigin?) { origin = initial }
  var snapshot: PassageOrigin? { lock.withLock { origin } }
  func observe(_ value: PassageOrigin) {
    lock.withLock {
      guard let previous = origin, previous.seek == value.seek,
            previous.generation == value.generation else { return }
      origin = value
    }
  }
}

struct PerformanceCoverage: Sendable {
  var bars = 0.0
  var seconds = 0.0
  var firstGapBars: Double?
  var continuousBars = 0.0
  var count = 0
  var disconnected = 0
  var info: Object {
    func rounded(_ x: Double) -> Double { (x*10).rounded(.down)/10 }
    var value: Object = ["arranged_bars":rounded(bars),"arranged_seconds":rounded(seconds),
                         "continuous_bars":rounded(continuousBars),"passages":count,
                         "unconnected_passages":disconnected]
    value["first_gap_bars"] = firstGapBars.map(rounded)
    return value
  }
}

extension PassageRack {
  // Count only the remaining score from the render cursor and the reachable
  // chain. Free play before an arrangement is never credited as prepared bars.
  func coverage(_ live: PassageStart?) -> PerformanceCoverage {
    var result = PerformanceCoverage()
    result.disconnected = waiting.count
    var next = live
    if let run = playing {
      let score = run.revision?.replacement.score ?? run.score
      let end = run.release.map { Double($0.upperBound)/(score.beat*MixDeck.hz) } ?? Double(score.draft.length)
      let beats = max(0,end-run.progress)
      result.bars = beats/4
      result.continuousBars = beats/4
      result.seconds = beats*score.beat
      result.count = 1
      if run.release != nil { return result }
      next = score.continuation
    }
    guard !waiting.isEmpty else { return result }
    var visited = Set<String>()
    while let start = next, let run = waiting[start.id], visited.insert(start.id).inserted {
      let score = run.score
      guard score.first.cue + PassageStart.tolerance >= start.ready else { break }
      let gap = (score.first.cue-start.position)/(score.beat*4)
      if score.first.cue-start.position > PassageStart.tolerance, result.firstGapBars == nil {
        result.firstGapBars = gap
      }
      let beats = Double(score.draft.length)
      result.bars += beats/4
      result.seconds += beats*score.beat
      if result.firstGapBars == nil { result.continuousBars += beats/4 }
      result.count += 1
      result.disconnected -= 1
      next = score.continuation
    }
    return result
  }
}
