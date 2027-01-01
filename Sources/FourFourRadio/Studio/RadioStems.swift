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
  private let ready: @MainActor @Sendable (String,StemSet?) -> Void
  private let report: @MainActor @Sendable (String) -> Void
  private struct Job {
    let song: Song
    let set: StemSet?
    var id: String { song.id + "/" + (set?.key ?? "default") }
    var label: String { self.set.map { $0.model.rawValue + " · " } ?? "" }
    var model: String { self.set?.model.rawValue ?? "original" }
  }
  private var pending: [Job] = []
  private var running: Job?
  private var started: ContinuousClock.Instant?

  // Include all earlier jobs, even if they belong to a different arrangement.
  // Never report the allowance (worker time left) as an ETA.
  func queueForecast() -> [String:[Object]] {
    let age = started.map { start -> Double in
      let t = start.duration(to:.now).components
      return Double(t.seconds) + Double(t.attoseconds)/1e18
    } ?? 0
    var queue = pending
    if let running { queue.insert(running,at:0) }
    var report = [String:[Object]]()
    var elapsed: Double? = 0
    let balance = allowance.remaining()
    for (index,job) in queue.enumerated() {
      let active = running?.id == job.id
      var row: Object = ["state":active ? "running" : "queued","position":index+1,
                         "stem_set":job.set?.key ?? "original"]
      if job.set?.start != nil { row["window_only"] = true }
      if job.set?.start == nil, let before = elapsed,
         let cost = allowance.estimate(job.model,duration:job.song.duration),
         cost > (active ? age : 0) {
        let eta = before + cost - (active ? age : 0)
        elapsed = eta
        row["eta_s"] = ceil(eta)
        if eta > balance { row["allowance_at_risk"] = true }
      } else {
        elapsed = nil
        row["eta_s"] = NSNull()
      }
      report[job.song.id,default:[]].append(row)
    }
    return report
  }
  private var playback = [URL]()
  private var requested = [URL]()
  private func remember(_ url: URL) {
    requested.removeAll { $0 == url }
    requested.append(url)
    if requested.count > StemAllowance.capacity { requested.removeFirst() }
  }
  func protectPlayback(_ urls: [URL]) { playback = urls }

  // Admit a complete tool request on one actor turn so the worker sees the
  // whole batch before it calculates disk requirements for the first job.
  func requestBatch(_ songs: [Song], checkOnly: Bool, set: StemSet?, original: Bool) throws -> [String:String] {
    var results = [String:String]()
    for song in songs {
      try Task.checkCancellation()
      results[song.id] = request(song,checkOnly:checkOnly,set:set,original:original)
    }
    return results
  }
  private var failed = [String:String]()
  private var shortage: (at:Date,available:Int64,limit:Int64)?
  // Keep paths, user metadata and Python errors out of model-visible messages.
  static func failure(_ error: Error) -> String {
    if let capacity = error as? StemBudget.Capacity { return capacity.localizedDescription }
    if let worker = error as? StemWorker.Failure { return worker.localizedDescription }
    if let error = error as? PlayerIssue, let message = error.errorDescription,
       ["Local separation timed out.","Missing local separation resource.",
        "The requested separation window runs past the end of the track.",
        "Unsupported recording length or rate.","Separation changed source timing.",
        "Invalid separation output.","Recording changed during separation."].contains(message) { return message }
    return "Could not read the source or prepare all outputs. Check local separation setup."
  }
  private var task: Task<Void,Never>?
  private var generation = UUID()

  init(lookup: @escaping Lookup = { StemSeparationService.radioStems(for:$0) },
       preferred: StemSet? = StemSet.automatic, allowance: StemAllowance = StemAllowance(),
       render: @escaping Render,
       completed: @escaping @MainActor @Sendable (Song,[String:URL]) -> Void = { _,_ in },
       ready: @escaping @MainActor @Sendable (String,StemSet?) -> Void = { _,_ in },
       report: @escaping @MainActor @Sendable (String) -> Void) {
    self.allowance = allowance
    self.preferred = preferred
    self.render = render
    self.lookup = lookup
    self.completed = completed
    self.ready = ready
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
            failed[Job(song:song,set:preferred).id] == nil else { continue }
      _ = request(song,checkOnly:false,set:preferred)
    }
  }

  var status: Object {
    var value: Object = ["remaining_seconds":Int(allowance.remaining()),"outstanding":pending.count+(running == nil ? 0 : 1),
     "capacity":StemAllowance.capacity,"cache_limit_gb":StemBudget.selectedGB()]
    if let shortage, shortage.limit == StemBudget.limit, Date().timeIntervalSince(shortage.at) < 60 {
      value["cache_available_mb"] = shortage.available/1_000_000
    }
    return value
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
      if let hit = try? StemSet.open(set.key,song.url) {
        if !checkOnly {
          _ = try? hit.hold()
          remember(song.url)
        }
        return "Ready · " + set.name + " · " + set.model.parts.joined(separator:", ") + tag
      }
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
    if checkOnly { return (failed[job.id].map { "Failed · " + $0 } ?? "No stems prepared") + tag }
    guard !Task.isCancelled else { return "Canceled" }
    guard allowance.remaining() >= 1 else { return "Local separation allowance exhausted. Use cached stems or existing audio." }
    guard pending.count+(running == nil ? 0 : 1) < StemAllowance.capacity else {
      return "Local stem queue full. Check readiness later or use existing audio."
    }
    failed[job.id] = nil
    pending.append(job)
    if set != nil { remember(song.url) }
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
      let start = ContinuousClock.now
      started = start
      let name = job.label + String(job.song.title.prefix(120))
      await report("Separating · " + name)
      let batch = StemBudget.Batch(upcoming:pending.compactMap { job in
        job.set.map { (job.song.url,$0) }
      },protected:playback + requested + [job.song.url],saved:{ try Repertoire.stemPins() })
      var ok = false
      var reason = "Incomplete separation outputs."
      do {
        try Task.checkCancellation()
        ok = try await allowance.run { [render] in
          if let set = job.set {
            try await StemWorker.render(job.song.url,set,batch:batch)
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
      } catch {
        ok = false
        reason = Self.failure(error)
        if case let StemBudget.Capacity.cache(_,available,limit) = error {
          shortage = (Date(),available,limit)
        }
      }
      guard generation == ticket, !Task.isCancelled else { return }
      if ok, job.set?.start == nil {
        let time = start.duration(to:.now).components
        allowance.observe(job.model,duration:job.song.duration,
                          elapsed:Double(time.seconds) + Double(time.attoseconds)/1e18)
        let files = StemSet.best(job.song.url)?.files ?? lookup(job.song.url)
        await completed(job.song,files)
        guard generation == ticket, !Task.isCancelled else { return }
      }
      if !ok { failed[job.id] = reason }
      else if job.set != nil { shortage = nil }
      running = nil
      if ok {
        await ready(job.song.id, job.set)
        guard generation == ticket, !Task.isCancelled else { return }
      }
      await report((ok ? "Stems ready · " : "Stem separation failed · ") + name + (ok ? "" : " · " + reason))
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
    playback.removeAll()
    requested.removeAll()
  }
}
