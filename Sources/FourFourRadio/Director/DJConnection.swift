// SPDX-License-Identifier: MIT
import Combine
import Foundation
import Network

/// One interrupted model turn. Keep the tool conversation on its existing task.
/// Never save provider payloads, audio or account credentials for a retry.
@MainActor final class DJConnection: ObservableObject {
  enum Notice: Equatable {
    case interrupted(automatic: Bool)
    case saved(UUID)

    var text: String {
      switch self {
      case .interrupted(true): "DJ offline. Retrying when the network returns."
      case .interrupted(false): "The DJ connection dropped. Resume this request?"
      case .saved: "The last request failed. Start it again from your saved message?"
      }
    }
  }

  @Published private(set) var notice: Notice?
  private var pending: (id: UUID, resume: CheckedContinuation<Void, Error>)?
  typealias Watch = (@escaping @MainActor @Sendable () -> Void) -> () -> Void
  private let watch: Watch
  private var stopWatching: (() -> Void)?

  init(watch: @escaping Watch = DJConnection.watchNetwork) { self.watch = watch }

  nonisolated private static func watchNetwork(_ connected: @escaping @MainActor @Sendable () -> Void) -> () -> Void {
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { path in
      if path.status == .satisfied { Task { @MainActor in connected() } }
    }
    monitor.start(queue: .global(qos: .utility))
    return { monitor.cancel() }
  }

  // A previous process has no in-memory exchange. Offer a fresh attempt only
  // for an unanswered listener message, and never replay it automatically.
  func restore(_ line: ChatLine?, work: DJWork?) {
    guard let line, line.listener, let work, work.kind == .listener,
          work.outcome == "Request failed", work.firstOutputSeconds == nil,
          work.tracks.isEmpty, line.text.prefix(600) == work.purpose else { return }
    notice = .saved(line.id)
  }

  func wait(offline: Bool) async throws {
    try Task.checkCancellation()
    guard pending == nil else { throw CancellationError() }
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        pending = (id, continuation)
        notice = .interrupted(automatic: offline)
        if offline {
          stopWatching = watch { [weak self] in
            if self?.pending?.id == id { self?.resume() }
          }
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        if self?.pending?.id == id { self?.cancel() }
      }
    }
    try Task.checkCancellation()
  }

  func resume() { take()?.resume() }
  func cancel() { take()?.resume(throwing: CancellationError()) }

  private func take() -> CheckedContinuation<Void, Error>? {
    let continuation = pending?.resume
    pending = nil
    stopWatching?()
    stopWatching = nil
    if notice != nil { notice = nil }
    return continuation
  }
}
