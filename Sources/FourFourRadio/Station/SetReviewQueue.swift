import Combine
import Foundation

/// Playback, library changes and listener turns take precedence. Opening the
/// app counts eligible transitions locally. Only a user action starts a backlog.
@MainActor final class SetReviewQueue: ObservableObject {
  private enum Mode { case recent, history }
  private var task: Task<Void, Never>?
  private var scan: Task<Void, Never>?
  private var recentSince = Date()
  private var changes = 0
  private var inProgress = false
  private var cooldown: Date?
  private let defaults: UserDefaults
  private static let setting = "reviewNewTransitions.v1"
  private static let purpose = DJTurn.FollowUp.review.purpose
  @Published private var mode: Mode?
  @Published private(set) var pending = 0
  @Published private(set) var status = ""
  @Published var automatic: Bool {
    didSet { defaults.set(automatic, forKey: Self.setting) }
  }
  var active: Bool { mode != nil }
  var reviewingRecent: Bool { mode == .recent }
  var batches: Int { (pending + SetReview.batchSize - 1) / SetReview.batchSize }

  init(_ defaults: UserDefaults) {
    self.defaults = defaults
    automatic = defaults.object(forKey: Self.setting) as? Bool ?? true
  }

  func refresh(_ station: Station) {
    scan?.cancel()
    let catalog = station.catalog
    guard let url = catalog.memoryURL else { pending = 0; return }
    scan = Task { [weak self] in
      do {
        let count = try await Task.detached(priority: .utility) {
          try SetReview.pending(MusicMemory(url), catalog: catalog).count
        }.value
        if !Task.isCancelled { self?.pending = count }
      } catch {
        if !Task.isCancelled { self?.status = error.localizedDescription }
      }
    }
  }

  func played(_ station: Station, directed: Bool) {
    refresh(station)
    guard directed, automatic, !station.researchBudget.disabled, station.spending.policy != .local else { return }
    changes += 1
    if changes >= SetReview.batchSize { finishRecent(station) }
  }

  func finishRecent(_ station: Station, delay: Int = 25) {
    guard automatic, changes > 0, !active, !station.researchBudget.disabled,
          station.spending.policy != .local else { return }
    mode = .recent
    schedule(station, delay: delay)
  }

  func startHistory(_ station: Station) {
    guard !active, !station.researchBudget.disabled, station.spending.policy != .local,
          station.catalog.memoryURL != nil else { return }
    mode = .history
    schedule(station, delay: 0)
  }

  func stop(_ station: Station, reset: Bool = false) {
    if station.researchBudget.question?.purpose == Self.purpose { station.researchBudget.withdraw() }
    mode = nil
    interrupt(station)
    changes = 0
    recentSince = Date()
    if reset {
      scan?.cancel()
      pending = 0
      status = ""
    } else { status = "Review paused" }
  }

  func interrupt(_ station: Station) {
    task?.cancel()
    task = nil
    if inProgress {
      station.conversations.playback.end("Review interrupted")
      station.work.finish(outcome: "Review interrupted")
      inProgress = false
    }
    if active { schedule(station, delay: 15) }
  }

  private func schedule(_ station: Station, delay: Int) {
    status = delay == 0 ? "Preparing review…" : "Waiting for a gap"
    task = Task(priority: .utility) { [weak station, weak self] in
      if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
      guard !Task.isCancelled, let self, let station else { return }
      await run(station)
    }
  }

  private func ready(_ station: Station) -> Bool {
    guard !station.working, station.connectionProgress == nil, !station.indexing,
          !station.researchBudget.disabled, station.spending.policy != .local else { return false }
    let state = station.audio
    guard state.playing else { return !state.preparing }
    return (cooldown ?? .distantPast) <= Date() && state.upcoming.count >= 2 &&
      state.immediateTarget == nil && !state.preparing && (state.head.mix.isEmpty || state.head.passage) &&
      (station.work.nextDate?.timeIntervalSinceNow ?? 100) > 40
  }

  private func run(_ station: Station) async {
    guard let mode, let url = station.catalog.memoryURL else { self.mode = nil; return }
    guard ready(station) else { schedule(station, delay: 15); return }
    let budget = station.researchBudget, spending = station.spending
    spending.refresh()
    let catalog = station.catalog, sets = station.setArchive.sets
    let since = mode == .recent ? recentSince : nil
    let count = changes
    do {
      let batch = try await Task.detached(priority: .utility) {
        try SetReview.prepare(MusicMemory(url), catalog: catalog, sets: sets, since: since)
      }.value
      try Task.checkCancellation()
      guard !batch.items.isEmpty else {
        self.mode = nil
        changes = max(0, changes - count)
        status = mode == .history ? "Up to date" : "No new reports to review"
        refresh(station)
        return
      }
      guard ready(station) else { schedule(station, delay: 15); return }
      if !spending.metered && budget.remaining == 0 {
        budget.propose(.review)
        status = "Waiting for permission in chat"
        return
      }
      var director = try station.musicDirector()
      status = "Reviewing \(batch.items.count) transitions…"
      inProgress = true
      director.transcript = station.work.begin(.review, purpose: Self.purpose,
        transcript: station.conversations.playback.begin(model: director.model))
      let result = try await director.review(batch, at: url, spending: spending.metered ? spending : nil, budget: budget)
      try Task.checkCancellation()
      for note in result.saved {
        let detail = note.source.components(separatedBy: " · ").dropFirst().first ?? ""
        let kind = note.isPairing ? "Pairing" : (note.tags.last ?? "Note").capitalized
        let line = "\(kind) · \(detail) · \(note.text)"
        director.transcript?(.init(1, RadioIdentity.title, "Saved", line, receipt: line))
      }
      station.conversations.playback.end(result.summary)
      station.work.finish(outcome: result.summary)
      inProgress = false
      status = result.summary
      changes = max(0, changes - count)
      cooldown = Date().addingTimeInterval(300)
      if result.checked == 0 { self.mode = nil; status = "History changed. Retry review." }
      else if batch.pending > result.checked {
        schedule(station, delay: station.audio.playing ? 20 : 2)
      } else { self.mode = nil }
      refresh(station)
      if !result.saved.isEmpty { await station.reviewSaved(url, graphChanged: result.added > 0) }
    } catch {
      guard !Task.isCancelled else { return }
      if inProgress {
        station.work.finish(outcome: "Review paused")
        station.conversations.playback.end("Review paused")
        inProgress = false
      }
      self.mode = nil
      changes = 0
      status = error is DJSpending.Exhausted ? "Review paused to leave credit for playback" : error.localizedDescription
    }
  }

  func permissionGranted(_ station: Station) {
    if active && !inProgress { task?.cancel(); schedule(station, delay: 0) }
  }
}
