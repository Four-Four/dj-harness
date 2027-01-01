// SPDX-License-Identifier: MIT
import Foundation

/// This is an invitation to reconsider a playable score. Separation never
/// changes a source in an existing rehearsal or player.
struct StemWatch: Sendable {
  let ids: [String]
  let since: ContinuousClock.Instant
  var lineage: String?
  var extras: [String] = []

  static var schema: Object {
    ["type":"array","items":["type":"string"],"maxItems":StemAllowance.capacity,
     "description":"Optional extra track IDs to watch. Every track in the score is watched automatically, even with []. Does not start jobs or change playback."]
  }
}

extension DeckPassage {
  // A job can start after the draft, or finish between rehearsal and arming.
  // Preserve the observation window through edits, even a chat-only revision.
  mutating func watchStems(since: ContinuousClock.Instant, inheriting previous: StemWatch? = nil,
                           extras: [String]? = nil) {
    let extra = extras ?? previous?.extras ?? []
    let tracks = draft.parts.filter { $0.sampler == nil }.map(\.id)
    revisit = StemWatch(ids:Set(tracks + extra).sorted(),since:previous?.since ?? since,
                        lineage:previous?.lineage ?? name,extras:extra)
  }
}

struct StemWindow: Sendable {
  let passage: String
  let watch: StemWatch
  let seconds: Double?
  var lineage: String { watch.lineage ?? passage }

  var info: Object {
    var row: Object = ["passage":passage,"revisit_stems":watch.ids]
    if let seconds { row["seconds_to_render"] = Int(seconds) }
    return row
  }
}

/// Main-actor station state. Join completions to the *current* waiting
/// rack, including a job that finished during rehearsal or preparation.
struct StemRevisits {
  private struct Arrival {
    let id: String
    let set: StemSet?
    let time: ContinuousClock.Instant
    var offered = Set<String>()
    var claimed = Set<String>()
    func matches(_ window: StemWindow) -> Bool {
      time >= window.watch.since && window.watch.ids.contains(id)
    }
    var info: Object {
      var row: Object = set?.info ?? ["stem_set":"original","stems":StemLane.allCases.map(\.rawValue)]
      row["id"] = id
      return row
    }
  }
  private var arrivals = [Arrival]()

  mutating func ready(_ id: String, set: StemSet?) {
    arrivals.removeAll { $0.id == id && $0.set == set }
    arrivals.append(Arrival(id:id,set:set,time:.now))
    if arrivals.count > 4 * StemAllowance.capacity { arrivals.removeFirst() }
  }

  // Batch near-simultaneous completions into one visit. A later completion
  // for the same passage can still wake the DJ. A regular turn never waits.
  mutating func claimVisit(_ windows: [StemWindow], now: ContinuousClock.Instant = .now) -> Bool {
    guard !arrivals.isEmpty else { return false }
    var claimed = false
    for w in windows {
      guard let seconds = w.seconds, seconds >= 20 else { continue }
      for i in arrivals.indices where arrivals[i].matches(w) {
        guard !arrivals[i].offered.contains(w.lineage), !arrivals[i].claimed.contains(w.lineage),
              seconds <= 23 || arrivals[i].time.duration(to:now) >= .seconds(3) else { continue }
        arrivals[i].claimed.insert(w.lineage)
        claimed = true
      }
    }
    return claimed
  }

  mutating func updates(_ windows: [StemWindow], freshOnly: Bool) -> [Object] {
    var rows = [Object]()
    for w in windows {
      var sets = [Object]()
      for i in arrivals.indices where arrivals[i].matches(w) {
        if freshOnly && arrivals[i].offered.contains(w.lineage) { continue }
        sets.append(arrivals[i].info)
        arrivals[i].offered.insert(w.lineage)
      }
      if sets.isEmpty { continue }
      var row = w.info
      row["ready"] = sets
      rows.append(row)
    }
    return rows
  }
}
