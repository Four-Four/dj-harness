// SPDX-License-Identifier: MIT
import Foundation

/// Owned by one call to select. Queue listener messages between complete
/// exchanges so provider tool calls and their results always stay together.
@MainActor final class ListenerInbox {
  private var pending = [String]()
  private var lastChat = Date()
  private var lastReminder: Date?
  private let publish: (@MainActor @Sendable (String) -> Bool)?
  nonisolated var canPublish: Bool { publish != nil }
  private(set) var lastPost: String?

  init(publish: (@MainActor @Sendable (String) -> Bool)? = nil) { self.publish = publish }

  func posted(_ text: String, at date: Date = Date()) {
    lastChat = date
    lastPost = text
  }

  func post(_ raw: String) -> String {
    let text = DJTurn.clean(raw)
    guard !text.isEmpty, text.count <= 400 else { return "Use one short chat message, up to 400 characters." }
    guard !Task.isCancelled, !hasPending, publish?(text) == true else {
      return "Not posted. Check for listener updates or a duplicate. Continue the set."
    }
    posted(text)
    return "Posted in chat. Continue the set without repeating it."
  }

  // Piggyback on a request already being made. Never start another turn to talk.
  func chatDue(at now: Date = Date()) -> Bool {
    guard canPublish, now.timeIntervalSince(lastChat) >= 60,
          lastReminder.map({ now.timeIntervalSince($0) >= 120 }) ?? true else { return false }
    lastReminder = now
    return true
  }

  var hasPending: Bool { !pending.isEmpty }
  private(set) var received = false
  func add(_ text: String) {
    lastChat = Date()
    pending.append(text)
    received = true
  }
  func take() -> String? {
    guard hasPending else { return nil }
    defer { pending.removeAll() }
    return pending.joined(separator:"\n")
  }
  static func interrupts(_ text: String) -> Bool {
    let normalized = text.lowercased().trimmingCharacters(in:.whitespacesAndNewlines.union(.punctuationCharacters))
    return ["stop","pause","skip","next","next track","skip track","stop playing","stop the music",
            "pause the music","skip this","skip this track","start over","start again","less chat please","stop talking","quiet please","no commentary","stop chatting"].contains(normalized)
      || text.lowercased().hasPrefix("/now ")
  }
}

/// One refill per drop below the requested amount of prepared music.
/// If a visit adds nothing, wait for progress or a new lead before trying again.
struct PlanningReserve {
  private(set) var target = 0
  private var lastLead: UUID?
  private var previous = 0.0
  private var armed = true

  mutating func set(_ bars: Int) {
    guard target != bars, (0...256).contains(bars) else { return }
    self = Self()
    target = bars
  }

  mutating func due(_ coverage: PerformanceCoverage, lead: UUID) -> Bool {
    guard target > 0 else { return false }
    let remaining = coverage.bars
    if remaining >= Double(target) || remaining > previous+4 {
      armed = true
    }
    previous = remaining
    guard remaining < Double(target), armed || lastLead != lead else { return false }
    lastLead = lead
    armed = false
    return true
  }
}
