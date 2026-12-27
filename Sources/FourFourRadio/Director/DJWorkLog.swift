import Combine
import Foundation

// Store only a short, public account of the work. The detailed tool log, API
// payloads, audio and permission balance are deliberately outside this history.
struct DJWork: Identifiable, Codable {
  enum Kind: String, Codable {
    case listener = "Listener request", refill = "Queue refill", research = "Research", review = "Set review"
  }
  let id: UUID
  let started: Date
  let kind: Kind
  let purpose: String
  var update = ""
  var plan: String?
  var tracks: [String] = []
  var steps: [String] = []
  var clipReports: [String]?
  var receipts: [String] = []
  var replies = 0
  var clipSeconds = 0
  var estimate: Double? = 0
  var outcome: String?
  // Optional for activity saved by older builds.
  var inputTokens: Int?
  var reusedTokens: Int?
  var writtenTokens: Int?

  var usageHelp: String {
    let cost = "Estimated API cost. Search fees may be incomplete."
    guard let inputTokens, inputTokens > 0, let reusedTokens, let writtenTokens else { return cost }
    let percent = (Double(reusedTokens) / Double(inputTokens)).formatted(.percent.precision(.fractionLength(0)))
    return "\(inputTokens.formatted()) input tokens. Reused \(reusedTokens.formatted()) (\(percent)). Wrote \(writtenTokens.formatted()) to the cache. " + cost
  }

  var metrics: String {
    var facts: [String] = []
    if replies > 0 { facts.append(replies == 1 ? "1 reply" : "\(replies) replies") }
    if clipSeconds > 0 { facts.append("\(clipSeconds)s audio sent") }
    if let estimate, estimate > 0 {
      facts.append("≈ " + estimate.formatted(.currency(code: "USD").precision(.fractionLength(2))))
    }
    return facts.joined(separator: " · ")
  }

  mutating func record(_ message: DirectorMessage) {
    if let usage = message.usage {
      replies += 1
      if let tokens = usage.tokens {
        inputTokens = (inputTokens ?? 0) + tokens.input
        reusedTokens = (reusedTokens ?? 0) + tokens.cached
        writtenTokens = (writtenTokens ?? 0) + tokens.written
      }
      clipSeconds += usage.audioSeconds ?? 0
      if let total = estimate, usage.access == DirectorAccess.apiKey.rawValue, let cost = usage.estimatedUSD {
        estimate = total + cost
      } else { estimate = nil }
      return
    }
    if let saved = message.receipt {
      if receipts.count < 30 { receipts.append(String(saved.prefix(180))) }
      return
    }
    if message.sender == RadioIdentity.title {
      if ["Clip sent", "Clip skipped"].contains(message.title) {
        if clipReports == nil { clipReports = [] }
        clipReports?.append(String(message.preview.prefix(450)))
      }
      return
    }
    let label: String
    switch message.title {
    case "list_tracks", "search_library", "browse_library": label = "Library search"
    case "request_stems": label = "Stem preparation"
    case "shape_delay": label = "Live dub delay"
    case "groovebox": label = "Drum machine"
    case "sample_bank": label = "Sampler"
    case "layer_sources": label = "Layer sources"
    case "compose_passage": label = "Deck arrangement"
    case "rehearse_passage": label = "Rehearsal"
    case "check_handoff": label = "Handoff check"
    case "schedule_passage": label = "Scheduling request"
    case "listen": label = "Requested audio"
    case "preview_transition": label = "Transition check"
    case "audition_transition": label = "Requested mix audition"
    case "repertoire": label = "Repertoire"
    case "review_performance": label = "Checking presented audio"
    case "revise_passage": label = "Revising live mix"
    case "find_passages": label = "Passage search"
    case "inspect_region": label = "Musical map"
    case "compare_transitions": label = "Comparing transitions"
    case "inspect_tracks": label = "Track details"
    case "Web search": label = "Web search"
    case "explore_connections": label = "Related tracks"
    case "recall_notes", "review_saved_work": label = "Notebook"
    case "library_coverage": label = "Library coverage"
    case "read_set": label = "Set timeline"
    case "handwritten_set_notes": label = "Handwritten notes"
    default: return
    }
    let detail = message.preview == "{}" ? "" : String(message.preview.prefix(180))
    let step = detail.isEmpty ? label : label + " · " + detail.replacingOccurrences(of: "\n", with: " / ")
    if steps.count == 24 { steps.removeFirst() }
    steps.append(step)
  }
}

@MainActor final class DJWorkLog: ObservableObject {
  @Published private(set) var history: [DJWork]
  @Published private(set) var current: DJWork?
  @Published private(set) var opening: OpeningPlan?
  private var lookup: Task<Void, Never>?
  private static let timingsKey = "djOpeningTimes.v1"
  private var timings: [String:[Double]] {
    defaults.dictionary(forKey: Self.timingsKey) as? [String:[Double]] ?? [:]
  }

  func startOpening(_ profile: OpeningPlan.Profile, memory: URL?, starts: [Date]) {
    guard let item = current, item.kind == .listener else { return }
    let measured = timings[profile.key] ?? []
    opening = OpeningPlan(started:item.started,profile:profile,previous:measured)
    guard measured.count < 3, let memory, starts.count >= 3 else { return }
    // Backfill only until enough direct timings exist. Do not block the DJ.
    let task = Task.detached(priority:.utility) {
      guard FileManager.default.fileExists(atPath:memory.path) else { return [Double]() }
      return try MusicMemory(memory).openingTimes(starts,profile:profile)
    }
    lookup = Task { [weak self] in
      let previous = try? await withTaskCancellationHandler(operation:{ try await task.value },onCancel:{ task.cancel() })
      guard let self, !Task.isCancelled, current?.id == item.id, let previous, previous.count >= 3 else { return }
      opening?.previous = previous
    }
  }

  func preparingAudio() {
    opening?.preparing = true
    opening?.activity = "Preparing the first track"
  }

  private func endOpening(save: Bool) {
    lookup?.cancel()
    lookup = nil
    guard let plan = opening else { return }
    opening = nil
    let elapsed = Date().timeIntervalSince(plan.started)
    guard save, (1...1800).contains(elapsed) else { return }
    var history = timings
    history[plan.profile.key] = Array(((history[plan.profile.key] ?? []) + [elapsed]).suffix(12))
    defaults.set(history,forKey:Self.timingsKey)
  }
  @Published private(set) var receipts: [String] = []
  func playback(_ text: String) {
    let entry = Date().formatted(date:.omitted,time:.standard) + " · " + String(text.prefix(480))
    receipts = Array((receipts + [entry]).suffix(72))
    defaults.set(receipts,forKey:"playbackReceipts.v1")
  }
  @Published var nextPurpose: String?
  @Published var nextDate: Date?
  @Published var caughtUp = false
  @Published var failed = false
  private let defaults: UserDefaults
  private static let key = "recentDJWork.v1"

  init(_ defaults: UserDefaults) {
    self.defaults = defaults
    receipts = defaults.stringArray(forKey:"playbackReceipts.v1") ?? []
    history = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([DJWork].self, from: $0) } ?? []
  }

  func begin(_ kind: DJWork.Kind, purpose: String, transcript: @escaping DirectorMessage.Sink) -> DirectorMessage.Sink {
    endOpening(save:false)
    let id = UUID()
    current = DJWork(id: id, started: Date(), kind: kind, purpose: String(purpose.prefix(600)))
    return { [weak self] message in
      guard let self, self.current?.id == id else { return }
      transcript(message)
      self.current?.record(message)
      self.opening?.receive(message)
    }
  }

  func finish(_ selection: Selection? = nil, queued: [Song] = [], outcome: String? = nil) {
    endOpening(save:selection != nil && !queued.isEmpty && outcome == nil)
    guard var item = current else { return }
    current = nil
    item.update = selection?.activity ?? String((selection?.reason ?? "").prefix(450))
    item.plan = selection?.setPlan?.nonempty
    item.tracks = queued.map { String([$0.title, $0.artist].filter { !$0.isEmpty }.joined(separator: " · ").prefix(180)) }
    for take in selection?.auditions ?? [] {
      let p = take.mix.overlap
      if let loop = p.loop { item.steps.append(loop.title + " · " + loop.request.summary) }
      let bass = p.style == .automatic ? " · Bass out \(Int(p.bassOut * 100))% / in \(Int(p.bassIn * 100))%" : ""
      item.steps.append("DJ chose \(p.style.rawValue) · Out \(radioTime(take.mix.exit)) → In \(radioTime(p.entry))" + bass)
    }
    item.outcome = outcome
    var recent = [item] + history.prefix(39)
    // Keep the saved record small even after a long, tool-heavy session.
    while let data = try? JSONEncoder().encode(recent) {
      if data.count <= 256 * 1024 {
        defaults.set(data, forKey: Self.key)
        break
      }
      recent.removeLast(max(1, recent.count / 4))
    }
    history = Array(recent)
  }

  func clear() {
    endOpening(save:false)
    defaults.removeObject(forKey:Self.timingsKey)
    current = nil
    history = []
    receipts = []
    defaults.removeObject(forKey:"playbackReceipts.v1")
    defaults.removeObject(forKey: Self.key)
  }
}
