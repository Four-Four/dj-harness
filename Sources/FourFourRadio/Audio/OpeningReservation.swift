// SPDX-License-Identifier: MIT
import Foundation

/// A bare next_id reserves the first pair for one DJ turn. The producer
/// verifies a backup in parallel but doesn't give it to MixBus yet.
struct OpeningReservation {
  let play: UUID
  let next: String
  let earliestBackup: Double
  private let fallback: Double
  var backup: ScheduledMix?
  var released = false

  init?(lead: MixDeck, next: Song) {
    guard next.handover == .automatic else { return nil }
    let end = min(lead.duration, lead.song.mixIntent.exitBefore ?? .infinity)
    let start = lead.position
    fallback = end - next.handover.lead * lead.speed
    // Leave the end blend available even on short tracks. Only constrain
    // automatic choices. A deliberate early passage or take is always legal.
    let bar = 240 / (lead.playbackBPM ?? 120) * lead.speed
    earliestBackup = min(start + 64 * bar, (start + end) / 2, fallback)
    guard earliestBackup > start + Self.armLead else { return nil }
    play = lead.playID
    self.next = next.id
  }

  // Authorize before the render block containing the exit. The mix itself
  // still begins on the verified sample, even on a delayed output route.
  private static let armLead = 2.0
  var deadline: Double { min(backup?.exit ?? earliestBackup, fallback) - Self.armLead }

  func info(at position: Double, rate: Double) -> Object {
    ["next_id":next, "deadline_seconds":deadline,
     "seconds_left":max(0, (deadline - position) / rate)]
  }
}
