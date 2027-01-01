import Foundation

struct DelayEdit: Codable {
  let passage: String
  var part: Int?
  var feedback, feedback_filter: Float?
  var beats: Double?

  func validate() throws {
    guard feedback != nil || feedback_filter != nil, (1...24).contains(part ?? 1),
          (0...0.94).contains(feedback ?? 0), (-1...1).contains(feedback_filter ?? 0),
          (0.0625...64).contains(beats ?? 1) else {
      throw PlayerIssue("Give feedback 0–0.94 or feedback_filter −1 to 1 and a ramp of 1/16–64 beats.")
    }
  }
}

enum PassageCommand {
  case snapshot(LiveSnapshot)
  case queuedScore(LiveSnapshot)
  case revise(LiveRevision)
  case release(String,Int,Int)
  case delay(DelayEdit)
  case status
  case nextStart
  case validate([DeckPassage])
  case arm(PassagePlayer)
  case armBatch([PassagePlayer],append:[Song])
  case cancel(String)
}

// The producer owns this rack. Only a complete, prepared score can displace
// ordinary placement. A future score reserves consecutive leads, not its samples.
final class PassageRack {
  var playing: PassagePlayer?
  private(set) var waiting: [String:PassagePlayer] = [:]
  var report: ((String) -> Void)?
  var recent: [String] = []

  func log(_ value: String) {
    recent.append(String(value.prefix(480)))
    if recent.count > 24 { recent.removeFirst() }
    report?(value)
  }
  func clear(_ reason: String) {
    for run in waiting.values { log("Canceled \(run.score.summary) · " + reason) }
    waiting.removeAll()
  }
  func cancel(_ key: String, reason: String) {
    if let run = waiting.removeValue(forKey:key) {
      log("Canceled \(run.score.summary) · " + reason)
    }
  }
  func start(_ key: String) -> PassagePlayer? {
    guard let run = waiting.removeValue(forKey:key) else { return nil }
    playing = run
    return run
  }
  var continuation: PassageStart? {
    playing?.revision?.replacement.score.continuation ?? playing?.score.continuation
  }

  func revise(_ revision: LiveRevision, order: [Song]) throws {
    guard let run = playing, run.score.name == revision.base, run.frame < revision.frame,
          run.revision == nil, run.release == nil else {
      throw PlayerIssue("The score changed, an edit is pending or the beat passed. Refresh deck_status.")
    }
    let score = revision.replacement.score
    let byID = Dictionary(order.map { ($0.id,$0) },uniquingKeysWith:{ a,_ in a })
    try score.checkDirections(byID)
    if let next = waiting[score.continuation.id] {
      try score.continuation.check(next.score,song:byID[score.continuation.id])
    }
    try run.arm(revision)
  }

  // Follow the scheduled chain instead of predicting from the audible lead.
  // A single-lead passage may finish on its own anchor.
  func nextStart(_ live: PassageStart?) -> PassageStart? {
    guard var next = continuation ?? live else { return nil }
    var visited = Set<String>()
    while visited.insert(next.id).inserted, let run = waiting[next.id] {
      next = run.score.continuation
    }
    return next
  }

  // Used both before a model finishes a turn and at the actual queue commit.
  // During preview, new leads may not have been added to the queue yet.
  func validate(_ scores: [DeckPassage], live: PassageStart?, order: [Song]) throws {
    let replacements = Set(scores.map { $0.first.song.id })
    let other = waiting.values.map(\.score).filter { !replacements.contains($0.first.song.id) }
    let plans = other + scores
    for score in scores {
      let id = score.first.song.id
      if let playing, playing.score.order.dropLast().contains(id) {
        throw PlayerIssue("This leader is already part of a running passage.")
      }
      let predecessor = plans.first { $0.first.song.id != id && $0.continuation.id == id }
      let release = predecessor?.continuation ?? continuation ?? live
      if let release, release.id == id {
        try release.check(score,song:order.first { $0.id == id })
      }
      // Also check a replacement upstream of an already accepted successor.
      if score.continuation.id != id,
         let later = other.first(where: { $0.first.song.id == score.continuation.id }) {
        try score.continuation.check(later,song:order.first { $0.id == score.continuation.id })
      }
    }
  }

  func check(_ run: PassagePlayer, order: [Song], current: MixDeck?, busy: Bool,
             live: PassageStart? = nil) throws {
    let score = run.score
    guard let i = order.firstIndex(where: { $0.id == score.first.song.id }),
          Array(order[i...].prefix(score.order.count).map(\.id)) == score.order else {
      throw PlayerIssue("Lead order does not match the queue.")
    }
    if busy, current?.song.id == score.first.song.id, playing?.score.continuation.id != score.first.song.id {
      throw PlayerIssue("The anchor already has a performance in progress.")
    }
    if let entry = order[i].mixIntent.enterAfter, i > 0, score.first.cue < entry {
      throw PlayerIssue("The anchor cue precedes its requested entry at \(entry) seconds.")
    }
    let position = live ?? current.map { PassageStart($0, at:$0.position, rate:$0.speed) }
    try validate([score],live:position,order:order)
    let byID = Dictionary(order.map { ($0.id,$0) },uniquingKeysWith:{ a,_ in a })
    try score.checkDirections(byID)
  }
  @discardableResult func arm(_ run: PassagePlayer, order: [Song], current: MixDeck?, busy: Bool,
                              live: PassageStart? = nil) -> String {
    install(run,order:order,current:current,busy:busy,live:live,prior:waiting[run.score.first.song.id])
  }

  // A rehearsal can span several turns. Validate the identity at the
  // commit point, including when a batch is staged on a separate rack.
  private func install(_ run: PassagePlayer, order: [Song], current: MixDeck?, busy: Bool,
                       live: PassageStart?, prior: PassagePlayer?) -> String {
    do {
      if let expected = run.score.replaces,
         prior?.score.name != expected || prior?.score.order != run.score.order {
        throw PlayerIssue("The pending passage or lead order changed. Refresh deck_status.")
      }
      try check(run,order:order,current:current,busy:busy,live:live)
      let key = run.score.first.song.id
      guard run.frame == 0, waiting[key] != nil || waiting.count < 4 else {
        throw PlayerIssue("Prepare a fresh performance or clear a pending passage.")
      }
      let reserved = Set(run.score.order.dropLast())
      for (other,scheduled) in waiting where other != key {
        let occupied = Set(scheduled.score.order.dropLast())
        guard !occupied.contains(key), !reserved.contains(other) else {
          throw PlayerIssue("Another passage already controls these lead changes.")
        }
      }
      cancel(key,reason:"revised")
      waiting[key] = run
      let text = "Scheduled \(run.score.summary) at \(radioTime(run.score.first.cue))"
      log(text)
      return text
    } catch {
      let text = "Rejected \(run.score.summary) · " + error.localizedDescription
      log(text)
      return text
    }
  }

  // Stage on a separate rack so a late cue or invalid successor cannot
  // replace any part of a good plan. Prepared players are only inspected.
  func armBatch(_ runs: [PassagePlayer], order: [Song], current: MixDeck?, busy: Bool,
                live: PassageStart?) throws {
    let keys = Set(runs.map { $0.score.first.song.id })
    guard (1...4).contains(runs.count), keys.count == runs.count else {
      throw PlayerIssue("Use one to four distinct starting tracks.")
    }
    let staged = PassageRack()
    staged.playing = playing
    staged.waiting = waiting.filter { !keys.contains($0.key) }
    for run in runs {
      let status = staged.install(run,order:order,current:current,busy:busy,live:live,
                                  prior:waiting[run.score.first.song.id])
      guard status.hasPrefix("Scheduled") else { throw PlayerIssue(status) }
    }
    try staged.validate(runs.map(\.score),live:live,order:order)
    let previous = waiting
    waiting = staged.waiting
    for key in keys {
      if let old = previous[key] { log("Canceled \(old.score.summary) · revised") }
    }
    for message in staged.recent { log(message) }
  }

  func reconcile(_ order: [Song], current: MixDeck?, busy: Bool, live: PassageStart? = nil) {
    for (key,run) in waiting {
      do { try check(run,order:order,current:current,busy:busy,live:live) }
      catch { cancel(key,reason:error.localizedDescription) }
    }
  }
}
