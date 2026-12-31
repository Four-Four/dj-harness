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
  var toolBytes: [String:Int]?
  var savedBytes: Int?
  var apiSeconds: Double?
  var firstOutputSeconds: Double?
  var planSeconds: Double?

  var openingMetrics: String {
    var facts: [String] = []
    if let firstOutputSeconds { facts.append(String(format:"First output %.1fs",firstOutputSeconds)) }
    if let planSeconds { facts.append(String(format:"Plan ready %.1fs",planSeconds)) }
    return facts.joined(separator:" · ")
  }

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
    if let size = message.delivery {
      if toolBytes == nil { toolBytes = [:] }
      toolBytes?[size.tool,default:0] += size.bytes
      savedBytes = (savedBytes ?? 0) + size.original - size.bytes
    }
    if let usage = message.usage {
      apiSeconds = (apiSeconds ?? 0) + (usage.responseSeconds ?? 0)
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
    guard let label = Self.label(for:message.title) else { return }
    let detail = message.preview == "{}" ? "" : String(message.preview.prefix(180))
    let step = detail.isEmpty ? label : label + " · " + detail.replacingOccurrences(of: "\n", with: " / ")
    if steps.count == 24 { steps.removeFirst() }
    steps.append(step)
  }

  // Unverified calls can identify work in progress, but only confirmed
  // receipts may put their results into the persistent activity log.
  static func liveLabel(for title: String) -> String? {
    switch title {
    case "post_chat": "DJ message"
    case "deck_status": "Deck and timing check"
    case "save_note","save_handoff": "Saving notes"
    case "choose_tracks": "Preparing the queue"
    case "connect_tracks": "Linking recordings"
    default: label(for:title)
    }
  }

  private static func label(for title: String) -> String? {
    switch title {
    case "start_opening": "Opening track"
    case "list_tracks", "search_library", "browse_library": "Library search"
    case "request_stems": "Stem preparation"
    case "compare_stems": "Comparing stems"
    case "shape_delay": "Live dub delay"
    case "groovebox": "Drum machine"
    case "sample_bank": "Sampler"
    case "layer_sources": "Layer sources"
    case "arrange_set": "Arranging sections"
    case "compose_passage": "Deck arrangement"
    case "rehearse_passage": "Rehearsal"
    case "check_plan": "Checking the set plan"
    case "check_handoff": "Handoff check"
    case "schedule_passage": "Scheduling request"
    case "listen": "Requested audio"
    case "preview_transition": "Transition check"
    case "audition_transition": "Requested mix audition"
    case "repertoire": "Repertoire"
    case "reserve_opening": "Preparing the first track"
    case "set_studio": "Editing a recorded set"
    case "review_performance": "Checking presented audio"
    case "revise_passage": "Revising live mix"
    case "find_passages": "Passage search"
    case "inspect_region": "Musical map"
    case "compare_transitions": "Comparing transitions"
    case "inspect_tracks": "Track details"
    case "Web search": "Web search"
    case "explore_connections": "Related tracks"
    case "recall_notes", "review_saved_work": "Notebook"
    case "library_coverage": "Library coverage"
    case "read_set": "Set timeline"
    case "handwritten_set_notes": "Handwritten notes"
    default: nil
    }
  }
}

@MainActor final class DJWorkLog: ObservableObject {
  // Scoped to this chat, independent of the rolling spending guard and the
  // bounded activity history. Retain counts only, even for interrupted turns.
  // Start a fresh cost/time pair on upgrade. Older chat totals have no
  // corresponding presentation count and would overstate the hourly rate.
  struct PlaybackMeter: Codable {
    var frames: Int64 = 0
    var replies = 0, unpriced = 0
    var estimate = 0.0
    var seconds: Double { Double(frames)/MixDeck.hz }
    var hourly: Double? {
      guard seconds >= 60, replies > 0, unpriced == 0 else { return nil }
      return 3600 * estimate / seconds
    }
  }

  struct Usage: Codable {
    var playback: PlaybackMeter?
    var started = Date()
    var replies = 0, unpriced = 0, clips = 0, input = 0, cached = 0, written = 0
    var estimate = 0.0, readUSD = 0.0, writeUSD = 0.0, outputUSD = 0.0
    var shortened = 0, results = 0
    mutating func add(_ event: DirectorMessage) {
      if let size = event.delivery {
        shortened += max(0,size.original-size.bytes)
        results += size.bytes
      }
      guard let u = event.usage else { return }
      if playback == nil { playback = PlaybackMeter() }
      playback?.replies += 1
      replies += 1
      clips += u.audioSeconds ?? 0
      if let t = u.tokens { input += t.input; cached += t.cached; written += t.written }
      guard u.access == DirectorAccess.apiKey.rawValue, let cost = u.estimatedUSD,
            let tokens = u.tokens, let provider = Provider(rawValue:u.provider),
            let price = DescriptionUsage.Rate.standard(provider,model:u.model,input:tokens.input) else {
        unpriced += 1
        playback?.unpriced += 1
        return
      }
      estimate += cost
      playback?.estimate += cost
      let amounts = price.components(tokens)
      readUSD += amounts.read
      writeUSD += amounts.write
      outputUSD += amounts.output
    }
  }
  @Published private(set) var usage: Usage
  private static let usageKey = "djChatUsage.v1"
  private var pendingFrames: Int64 = 0

  // Each completion can cover just a few milliseconds. Aggregate before
  // notifying SwiftUI or writing defaults, and drain the remainder on pause.
  func presented(_ frames: Int) {
    guard frames > 0 else { return }
    pendingFrames += Int64(frames)
    if pendingFrames >= Int64(10 * MixDeck.hz) { flushPlayback() }
  }

  func flushPlayback() {
    guard pendingFrames > 0 else { return }
    var meter = usage.playback ?? PlaybackMeter()
    meter.frames += pendingFrames
    pendingFrames = 0
    usage.playback = meter
    saveUsage()
  }

  func newChat() {
    pendingFrames = 0
    expected = nil
    usage = Usage()
    defaults.removeObject(forKey:Self.usageKey)
  }
  private func saveUsage() {
    if let data = try? JSONEncoder().encode(usage) { defaults.set(data,forKey:Self.usageKey) }
  }

  @Published private(set) var history: [DJWork]
  @Published private(set) var current: DJWork?
  @Published private(set) var opening: OpeningPlan?
  private var lookup: Task<Void, Never>?
  private static let timingsKey = "djOpeningTimes.v1"
  private var timings: [String:[Double]] {
    defaults.dictionary(forKey: Self.timingsKey) as? [String:[Double]] ?? [:]
  }

  private var expected: (item: UUID, track: String, play: UUID?, enqueued: Date)?

  func expectOpening(_ track: String, play: UUID?) {
    guard let item = current, opening != nil else { return }
    expected = (item.id,track,play,Date())
  }

  // An early start may present audio before the model has finished planning.
  // A normal selection can present after this request has moved into history.
  func firstOutput(_ play: UUID, track: String, at date: Date) {
    guard let pending = expected, date >= pending.enqueued else { return }
    guard date.timeIntervalSince(pending.enqueued) <= 60 else { expected = nil; return }
    guard track == pending.track, pending.play == nil || pending.play == play else { return }
    expected = nil
    if let item = current, item.id == pending.item {
      current?.firstOutputSeconds = date.timeIntervalSince(item.started)
    } else if let i = history.firstIndex(where:{ $0.id == pending.item }) {
      var recent = history
      recent[i].firstOutputSeconds = date.timeIntervalSince(recent[i].started)
      saveHistory(recent)
    }
  }

  func startOpening(_ profile: OpeningPlan.Profile, memory: URL?, starts: [Date]) {
    guard let item = current, item.kind == .listener else { return }
    expected = nil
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

  func startedOpening(_ song: Song) {
    endOpening(save:true)
    current?.tracks = [song.title + " · " + song.artist]
    playback("Opening track · " + song.title + " · Planning continues")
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
    usage = defaults.data(forKey:Self.usageKey).flatMap { try? JSONDecoder().decode(Usage.self,from:$0) } ?? Usage()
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
      if message.usage != nil || message.delivery != nil {
        self.usage.add(message)
        if message.usage != nil { self.saveUsage() }
      }
      self.current?.record(message)
      self.opening?.receive(message)
    }
  }

  func finish(_ selection: Selection? = nil, queued: [Song] = [], outcome: String? = nil) {
    endOpening(save:selection != nil && !queued.isEmpty && outcome == nil)
    guard var item = current else { return }
    if selection != nil, outcome == nil, item.firstOutputSeconds != nil || expected?.item == item.id {
      item.planSeconds = Date().timeIntervalSince(item.started)
    }
    saveUsage()
    current = nil
    item.update = selection?.activity ?? String((selection?.reason ?? "").prefix(450))
    item.plan = selection?.setPlan?.nonempty
    item.tracks += queued.map { String([$0.title, $0.artist].filter { !$0.isEmpty }.joined(separator: " · ").prefix(180)) }
    for take in selection?.auditions ?? [] {
      let p = take.mix.overlap
      if let loop = p.loop { item.steps.append(loop.title + " · " + loop.request.summary) }
      let bass = p.style == .automatic ? " · Bass out \(Int(p.bassOut * 100))% / in \(Int(p.bassIn * 100))%" : ""
      item.steps.append("DJ chose \(p.style.rawValue) · Out \(radioTime(take.mix.exit)) → In \(radioTime(p.entry))" + bass)
    }
    item.outcome = outcome
    saveHistory([item] + history.prefix(39))
  }

  private func saveHistory(_ items: [DJWork]) {
    var recent = items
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
    newChat()
    endOpening(save:false)
    defaults.removeObject(forKey:Self.timingsKey)
    current = nil
    history = []
    receipts = []
    defaults.removeObject(forKey:"playbackReceipts.v1")
    defaults.removeObject(forKey: Self.key)
  }
}
