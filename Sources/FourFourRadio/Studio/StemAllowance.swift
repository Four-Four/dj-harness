// SPDX-License-Identifier: MIT
import Foundation

/// Counts occupied worker time, including failed attempts. The station owns
/// one ledger across library changes and new conversations. The standalone
/// batch upgrader uses the same disk lock but has no model-driven queue.
final class StemAllowance: @unchecked Sendable {
  static let key = "stemWorkerMinutesPerHour"
  static let choices = [0, 5, 15, 30, 60]
  static let defaultMinutes = 15
  static let capacity = 12
  private static let history = "stemWorkerUsage.v1"
  private let lock = NSLock()
  private let defaults: UserDefaults?
  private var completed: [[Double]]
  private var start: Date?

  init(_ defaults: UserDefaults? = nil) {
    self.defaults = defaults
    completed = (defaults?.array(forKey:Self.history) as? [[Double]] ?? []).filter {
      $0.count == 2 && $0[0].isFinite && $0[1].isFinite && $0[1] > 0
    }
  }

  private func available(_ now: Date) -> Double {
    let selected = defaults?.object(forKey:Self.key) as? Int ?? Self.defaultMinutes
    let minutes = Self.choices.contains(selected) ? selected : Self.defaultMinutes
    completed.removeAll { $0[0] <= now.timeIntervalSince1970-3600 }
    let used = completed.reduce(0.0) { $0+$1[1] }
    let live = start.map { max(0,now.timeIntervalSince($0)) } ?? 0
    return max(0,Double(minutes*60)-used-live)
  }

  func remaining(_ now: Date = Date()) -> Double { lock.withLock { available(now) } }

  func begin(_ now: Date = Date()) -> Bool {
    lock.withLock {
      guard start == nil, available(now) >= 1 else { return false }
      start = now
      return true
    }
  }

  func finish(_ now: Date = Date()) {
    lock.withLock {
      guard let start else { return }
      self.start = nil
      completed.append([now.timeIntervalSince1970,max(1,now.timeIntervalSince(start))])
      defaults?.set(completed,forKey:Self.history)
    }
  }

  struct Exhausted: Error {}
  func run(_ work: @escaping @Sendable () async throws -> Bool) async throws -> Bool {
    guard begin() else { throw Exhausted() }
    defer { finish() }
    return try await withThrowingTaskGroup(of:Bool.self) { group in
      group.addTask { try await work() }
      group.addTask {
        while true {
          let left = self.remaining()
          guard left > 0 else { throw Exhausted() }
          try await Task.sleep(for:.seconds(min(1,left)))
        }
      }
      defer { group.cancelAll() }
      return try await group.next() ?? false
    }
  }
}
