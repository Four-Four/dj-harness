import Foundation

// All times are in the final lead's recording, never the listener's delayed
// clock. Share the existing immutable grid. The producer must not open a file.
struct PassageStart: Sendable {
  let id: String
  let position: Double
  let rate: Double
  private let duration: Double
  private let beats: [Beat]
  private let intent: MixIntent

  init(_ deck: MixDeck, at seconds: Double, rate: Double) {
    id = deck.song.id
    position = seconds
    self.rate = rate
    duration = deck.duration
    beats = deck.beats
    intent = deck.song.mixIntent
  }

  var ready: Double { position + MixDeck.recoveryDistance(rate) }

  // Match the producer's sample rounding at an exact boundary, e.g. a cue
  // at 123 BPM following a part whose start and end were rounded separately.
  static let tolerance = 0.55 / MixDeck.hz
  func info(for song: Song? = nil) -> Object {
    let limits = song?.mixIntent ?? intent
    let start = max(ready - Self.tolerance, limits.earliestExit)
    let end = min(duration - 0.001, limits.exitBefore ?? .infinity)
    var value: Object = ["id":id, "release_seconds":position, "rate":rate, "ready_seconds":ready]
    var lo = 0, hi = beats.count
    while lo < hi {
      let mid = (lo+hi)/2
      if beats[mid].time < start { lo = mid+1 } else { hi = mid }
    }
    for b in beats[lo...] {
      if b.time >= end { break }
      guard (40...300).contains(b.bpm), b.time+60/b.bpm <= end else { continue }
      if value["earliest_cue_seconds"] == nil { value["earliest_cue_seconds"] = b.time }
      if b.downbeat {
        value["earliest_downbeat_seconds"] = b.time
        break
      }
    }
    if value["earliest_cue_seconds"] == nil { value["unavailable"] = "No safe grid beat left. Choose another anchor." }
    return value
  }

  func check(_ score: DeckPassage, song: Song? = nil) throws {
    let cue = score.first.cue
    guard cue + Self.tolerance < ready else { return }
    let reason = cue + Self.tolerance < position
      ? "The renderer has passed the cue or will pass it before release."
      : "The previous tempo change is still settling at that cue."
    let next = try Director.json(info(for:song))
    throw PlayerIssue("\(reason) Revise the first cue. next_start \(next)")
  }
}

// A turn may span a normal lead change. Only the exact deck instances
// already reserved for that turn can authorize the new live anchor.
struct PassageOrigin: Sendable {
  let seek: UUID?
  let generation: UUID
  var plays: [String:UUID] = [:]
}
