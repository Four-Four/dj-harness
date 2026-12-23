import Foundation
import RadioBackend

// One local worker for the station, independent of the lifetime of a DJ turn.
// The caller supplies a resolved library song, never a path from the model.
actor RadioStems {
  typealias Render = @Sendable (URL) async throws -> [String:URL]
  typealias Lookup = @Sendable (URL) -> [String:URL]
  private let render: Render
  private let lookup: Lookup
  private let report: @MainActor @Sendable (String) -> Void
  private var pending: [Song] = []
  private var running: Song?
  private var failed = Set<String>()
  private var task: Task<Void,Never>?
  private var generation = UUID()

  init(lookup: @escaping Lookup = { StemSeparationService.radioStems(for:$0) },
       render: @escaping Render,
       report: @escaping @MainActor @Sendable (String) -> Void) {
    self.render = render
    self.lookup = lookup
    self.report = report
  }

  func request(_ song: Song, checkOnly: Bool) -> String {
    if running?.id == song.id { return "Separating locally" }
    if let i = pending.firstIndex(where: { $0.id == song.id }) { return "Queued · position \(i+1)" }
    let found = lookup(song.url)
    if !found.isEmpty { return "Ready · " + found.keys.sorted().joined(separator:", ") }
    if checkOnly { return failed.contains(song.id) ? "Failed · choose another source or retry" : "No stems prepared" }
    guard !Task.isCancelled else { return "Cancelled" }
    failed.remove(song.id)
    pending.append(song)
    let ticket = generation
    if task == nil {
      task = Task.detached(priority:.utility) { [weak self] in await self?.drain(ticket) }
    }
    return "Queued for local separation · keep playing and check later"
  }

  private func drain(_ ticket: UUID) async {
    while generation == ticket, !pending.isEmpty, !Task.isCancelled {
      let song = pending.removeFirst()
      running = song
      let name = String(song.title.prefix(120))
      await report("Separating · " + name)
      var ok = false
      do {
        try Task.checkCancellation()
        let result = try await render(song.url)
        ok = Set(result.keys) == ["vocals","drums","bass","instruments"]
      } catch { ok = false }
      guard generation == ticket, !Task.isCancelled else { return }
      if !ok { failed.insert(song.id) }
      running = nil
      await report((ok ? "Stems ready · " : "Stem separation failed · ") + name)
    }
    if generation == ticket { task = nil }
  }

  func cancelAll() {
    generation = UUID()
    task?.cancel()
    task = nil
    running = nil
    pending.removeAll()
    failed.removeAll()
  }
}
