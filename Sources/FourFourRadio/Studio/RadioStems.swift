import Foundation
import RadioBackend

// One local worker for the station, independent of the lifetime of a DJ turn.
// The caller supplies a resolved library song, never a path from the model.
actor RadioStems {
  typealias Render = @Sendable (URL) async throws -> [String:URL]
  typealias Lookup = @Sendable (URL) -> [String:URL]
  private let allowance: StemAllowance
  private let render: Render
  private let preferred: StemSet?
  private let lookup: Lookup
  private let completed: @MainActor @Sendable (Song,[String:URL]) -> Void
  private let report: @MainActor @Sendable (String) -> Void
  private struct Job {
    let song: Song
    let set: StemSet?
    var id: String { song.id + "/" + (set?.key ?? "default") }
    var label: String { self.set.map { $0.model.rawValue + " · " } ?? "" }
  }
  private var pending: [Job] = []
  private var running: Job?
  private var failed = Set<String>()
  private var task: Task<Void,Never>?
  private var generation = UUID()

  init(lookup: @escaping Lookup = { StemSeparationService.radioStems(for:$0) },
       preferred: StemSet? = StemSet.automatic, allowance: StemAllowance = StemAllowance(),
       render: @escaping Render,
       completed: @escaping @MainActor @Sendable (Song,[String:URL]) -> Void = { _,_ in },
       report: @escaping @MainActor @Sendable (String) -> Void) {
    self.allowance = allowance
    self.preferred = preferred
    self.render = render
    self.lookup = lookup
    self.completed = completed
    self.report = report
  }

  // The local app can also read older HPSS results. Never advertise a
  // frequency split as a separated vocal, or send a cache path to a model.
  static func method(_ files: [String:URL]) -> String? {
    guard let url = files.values.first else { return nil }
    let directory = url.deletingLastPathComponent().lastPathComponent
    for set in [StemSet.fine,StemSet.bs] where directory == set.key { return set.name }
    if url.pathExtension.lowercased() == "wav" { return "Sidecar" }
    if url.pathComponents.contains(where:{ $0.hasPrefix("hpss-") }) { return "HPSS" }
    if url.pathComponents.contains(where:{ $0.hasPrefix("demucs-") }) ||
       url.path.contains("/DJ Harness/Stems/") { return "Demucs" }
    return "Unknown"
  }

  static func handle(_ files: [String:URL]) -> String {
    let directory = files.values.first?.deletingLastPathComponent().lastPathComponent
    return [StemSet.bs,StemSet.fine].first { $0.key == directory }?.key ?? "original"
  }

  static func available(_ url: URL) -> [String:URL] {
    StemSet.best(url)?.files ?? StemSeparationService.radioStems(for:url)
  }

  // Only upgrade material that already has a legacy separation. Deliberate
  // user sidecars and untouched library titles never trigger speculative jobs.
  func upgradeCached(_ songs: [Song]) {
    guard let preferred else { return }
    for song in songs {
      if (try? StemSet.open(preferred.key,song.url)) != nil { continue }
      guard let method = Self.method(lookup(song.url)), ["HPSS","Demucs"].contains(method),
            !failed.contains(Job(song:song,set:preferred).id) else { continue }
      _ = request(song,checkOnly:false,set:preferred)
    }
  }

  var status: Object {
    ["remaining_seconds":Int(allowance.remaining()),"outstanding":pending.count+(running == nil ? 0 : 1),
     "capacity":StemAllowance.capacity]
  }

  func request(_ song: Song, checkOnly: Bool, set: StemSet? = nil, original: Bool = false) -> String {
    if set == nil && !original {
      let best = StemSet.best(song.url)
      if let preferred, best?.spec != preferred {
        let status = request(song,checkOnly:checkOnly,set:preferred)
        let previous = best?.files ?? lookup(song.url)
        if let fallback = Self.method(previous) {
          return preferred.name + " · " + status + " · available now " + fallback
            + " · stem_set " + (best?.spec.key ?? "original")
        }
        return status
      }
      if let best { return request(song,checkOnly:checkOnly,set:best.spec) }
    }
    let job = Job(song:song,set:set)
    let tag = set.map { " · stem_set " + $0.key } ?? ""
    if running?.id == job.id { return "Separating locally" + tag }
    if let i = pending.firstIndex(where: { $0.id == job.id }) { return "Queued · position \(i+1)" + tag }
    if let set {
      if (try? StemSet.open(set.key,song.url)) != nil { return "Ready · " + set.name + " · " + set.model.parts.joined(separator:", ") + tag }
      if !set.model.ready { return "Unavailable on this Mac · " + set.model.rawValue }
      if let start = set.start, let span = set.seconds, song.duration > 0, start+span > song.duration+1 {
        return "Requested window exceeds this recording."
      }
    }
    let found = set == nil ? lookup(song.url) : [:]
    if let method = Self.method(found) {
      let status = "Ready · " + found.keys.sorted().joined(separator:", ")
      if method != "HPSS" { return status }
      if !StemSeparationService.radioUsesDemucs { return status + " · HPSS approximate split. Avoid exposed solos." }
      if checkOnly { return status + " · HPSS split. Request again to upgrade to Demucs." }
    }
    if checkOnly { return (failed.contains(job.id) ? "Failed · choose another source or retry" : "No stems prepared") + tag }
    guard !Task.isCancelled else { return "Cancelled" }
    guard allowance.remaining() >= 1 else { return "Local separation allowance exhausted. Use cached stems or existing audio." }
    guard pending.count+(running == nil ? 0 : 1) < StemAllowance.capacity else {
      return "Local stem queue full. Check readiness later or use existing audio."
    }
    failed.remove(job.id)
    pending.append(job)
    let ticket = generation
    if task == nil {
      task = Task.detached(priority:.utility) { [weak self] in await self?.drain(ticket) }
    }
    return "Queued for local separation · keep playing and check later" + tag
  }

  private func drain(_ ticket: UUID) async {
    while generation == ticket, !pending.isEmpty, !Task.isCancelled {
      let job = pending.removeFirst()
      running = job
      let name = job.label + String(job.song.title.prefix(120))
      await report("Separating · " + name)
      var ok = false
      do {
        try Task.checkCancellation()
        ok = try await allowance.run { [render] in
          if let set = job.set {
            try await StemWorker.render(job.song.url,set)
            return (try? StemSet.open(set.key,job.song.url)) != nil
          }
          let result = try await render(job.song.url)
          return Set(result.keys) == ["vocals","drums","bass","instruments"]
        }
      } catch is StemAllowance.Exhausted {
        guard generation == ticket, !Task.isCancelled else { return }
        running = nil
        pending.removeAll()
        await report("Local separation allowance reached. Pending requests cleared.")
        continue
      } catch { ok = false }
      guard generation == ticket, !Task.isCancelled else { return }
      if ok, job.set?.start == nil {
        let files = StemSet.best(job.song.url)?.files ?? lookup(job.song.url)
        await completed(job.song,files)
        guard generation == ticket, !Task.isCancelled else { return }
      }
      if !ok { failed.insert(job.id) }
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
