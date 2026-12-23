import Foundation

enum ConnectionAnalysis {
  struct Progress: Sendable, Equatable {
    var processed = 0
    var total = 0
    var saved = 0
    var usage = DescriptionTotals()
    var exploration: LibraryExploration.Activity?
    var skipped: Int { exploration == nil ? processed - saved : 0 }
    var firstFailure: String?
    var timing: String? {
      guard usage.timedResponses > 0 else { return nil }
      let average = usage.responseSeconds / Double(usage.timedResponses)
      let text = "\(average.formatted(.number.precision(.fractionLength(1))))s per request"
      guard exploration == nil, processed < total, usage.timedResponses >= 2 else { return text }
      let remaining = (total - processed + 9) / 10
      let time = Duration.seconds(average * Double(remaining))
      return text + " · about " + time.formatted(.units(allowed: [.hours, .minutes, .seconds],
        width: .abbreviated, maximumUnitCount: 2)) + " left"
    }
    var status: String {
      if let exploration {
        return "\(processed) of \(total) requests · \(exploration.counts)" +
          (exploration.last.isEmpty ? "" : "\n" + exploration.last)
      }
      return "\(processed.formatted()) of \(total.formatted())" +
        (skipped > 0 ? " · \(skipped) unreadable or changed" : "") +
        (firstFailure.map { "\n" + $0 } ?? "")
    }
  }

  // Persist a reason for interrupted reviews without writing provider messages,
  // prompts or track data to preferences. A crash leaves the last checkpoint.
  struct Checkpoint: Codable, Equatable {
    enum Outcome: String, Codable {
      case interrupted, stopped, complete, rejected, network, usageLimit, account, error
    }
    let date: Date
    let saved: Int
    let skipped: Int
    let outcome: Outcome
    let explorationCounts: String?
    let reachedLimit: Bool?

    init(_ progress: Progress, outcome: Outcome) {
      date = Date()
      saved = progress.saved
      skipped = progress.skipped
      self.outcome = outcome
      explorationCounts = progress.exploration?.outcome
      reachedLimit = progress.exploration?.reachedLimit
    }

    static func reason(_ error: Error) -> Outcome {
      if error is URLError || LibraryExploration.canRetry(error) { return .network }
      if let failure = error as? PlanFailure {
        return failure.code == "subscription_sharing_usage_limit_exceeded" ? .usageLimit : .account
      }
      if let failure = error as? PlayerIssue, failure.isInvalidDescription { return .rejected }
      return .error
    }

    var summary: String {
      let status: String = switch outcome {
      case .interrupted: "Review interrupted after the last checkpoint"
      case .stopped: "Review stopped"
      case .complete: "Review complete"
      case .rejected: "Review stopped at an invalid model response"
      case .network: "Review stopped after a network error"
      case .usageLimit: "Review reached the ChatGPT usage limit"
      case .account: "Review stopped after a provider error"
      case .error: "Review failed"
      }
      if let explorationCounts {
        return (reachedLimit == true ? "Response limit reached" : status) + " · " + explorationCounts
      }
      return status + " · \(saved.formatted()) saved" + (skipped > 0 ? " · \(skipped.formatted()) skipped" : "")
    }
  }

  struct Report: Equatable {
    let finished: Date
    let usingModel: Bool
    let message: String
    let warning: Bool
    let usage: DescriptionTotals
    var directorAnswer: String?

    init(previous: Checkpoint) {
      finished = previous.date
      usingModel = true
      message = previous.summary
      warning = previous.outcome != .complete || previous.skipped > 0 || previous.reachedLimit == true
      usage = DescriptionTotals()
    }

    init(usingModel: Bool, progress: Progress, stopped: Bool = false, failure: String? = nil) {
      finished = Date()
      self.usingModel = usingModel
      usage = progress.usage
      if let session = progress.exploration {
        warning = stopped || failure != nil || session.reachedLimit
        let status = stopped ? "Exploration stopped" : failure != nil ? "Exploration failed" :
          session.reachedLimit ? "Response limit reached" : "Exploration complete"
        message = status + " · " + session.outcome + (failure.map { "\n" + $0 } ?? "")
        directorAnswer = session.answer.nonempty
        return
      }
      let task = usingModel ? "Model review" : "Audio scan"
      let counts = "\(progress.saved.formatted()) saved · \(progress.skipped.formatted()) skipped"
      warning = stopped || failure != nil || progress.skipped > 0
      if stopped {
        message = "\(task) stopped · \(counts)"
      } else if let failure {
        message = "\(task) failed · \(counts)\n\(failure)"
      } else if progress.total == 0 {
        message = usingModel ? "All tracks already reviewed" : "All tracks already sampled"
      } else {
        let outcome = progress.saved == 0 ? "failed" : "complete"
        message = "\(task) \(outcome) · \(counts)" + (progress.firstFailure.map { "\n" + $0 } ?? "")
      }
    }
  }

  static func load(_ library: Catalog) throws -> MusicGraph {
    let memory = try library.memoryURL.map(MusicMemory.init)
    var graph = try MusicGraph(catalog: library, profiles: memory?.profiles(for: library) ?? [:])
    graph.apply(try memory?.connectionNotes() ?? [])
    return graph
  }

  // Background work only. The reader is confined to one track at a time. Save each
  // completed batch so cancellation and relaunch only cost the unfinished batch.
  static func run(_ library: Catalog, director: Director?, limit: Int,
                  comparisonIDs: [String]? = nil,
                  report: @Sendable (Progress) async -> Void) async throws -> Progress {
    guard let database = library.memoryURL else { throw PlayerIssue("Open a music library first.") }
    let memory = try MusicMemory(database)
    let existing = try memory.profiles(for: library)
    func sampled(_ song: Song) -> Bool {
      existing[song.id]?.excerpts != nil || library.sound.savedExcerpts[song.id] != nil
    }
    let pending = library.songs.filter { song in
      director == nil ? !sampled(song)
        : library.material[song.id] == nil && existing[song.id]?.interpretation == nil
    }
    // A new library is shuffled. Prioritize the sample when generating descriptions
    // so that both kinds of evidence are available for the same pilot tracks.
    let candidates: [Song]
    if let ids = comparisonIDs {
      guard let director, director.canSendClips else { throw PlayerIssue(AudioComparison.requirement) }
      guard (1...AudioComparison.limit).contains(ids.count), Set(ids).count == ids.count,
            ids == AudioComparison.candidates(in: library, model: director.model,
                                              effort: director.descriptionEffort).map(\.id),
            ids.allSatisfy({ existing[$0]?.interpretation != nil && existing[$0]?.audioComparison == nil })
      else { throw PlayerIssue("The comparison selection changed. Review the tracks and try again.") }
      candidates = ids.compactMap { library.byID[$0] }
    } else if director != nil {
      candidates = pending.filter(sampled) + pending.filter { !sampled($0) }
    } else { candidates = pending }
    let total = min(candidates.count, max(0, limit))
    var progress = Progress(total: total)
    await report(progress)
    let batchSize = director == nil ? 16 : 10
    for start in stride(from: 0, to: total, by: batchSize) {
      try Task.checkCancellation()
      let batch = candidates[start..<min(start + batchSize, total)]
      var work = [(Song, RecordingProfile)]()
      for song in batch {
        try Task.checkCancellation()
        guard var record = existing[song.id] ?? RecordingProfile(song) else {
          if progress.firstFailure == nil { progress.firstFailure = "File details unavailable for \(song.title)." }
          continue
        }
        if director == nil {
          do { record.excerpts = try autoreleasepool { try TrackInspection.sample(song.url) } }
          catch is CancellationError { throw CancellationError() }
          catch {
            if progress.firstFailure == nil {
              do {
                let file = try FileHandle(forReadingFrom: song.url)
                try? file.close()
                progress.firstFailure = "\(song.title) · \(error.localizedDescription)"
              } catch {
                progress.firstFailure = "\(song.title) · \(error.localizedDescription)"
              }
            }
            continue
          }
        }
        if record.validated(for: song) != nil { work.append((song, record)) }
      }
      if let director, !work.isEmpty {
        let descriptions: [String: RecordingProfile.Interpretation]
        do {
          descriptions = try await director.describeRecordings(work.map(\.0), in: library,
                                                               compareAudio: comparisonIDs != nil) { entry in
            progress.usage.add(entry)
            try memory.recordUsage(entry)
          }
        } catch {
          await report(progress)
          throw error
        }
        for i in work.indices {
          let description = descriptions[work[i].0.id]
          if comparisonIDs != nil { work[i].1.audioComparison = description }
          else { work[i].1.interpretation = description }
        }
      }
      try Task.checkCancellation()
      let saved = try memory.saveProfiles(work.map(\.1), for: library)
      progress.processed += batch.count
      progress.saved += saved
      if saved < batch.count, progress.firstFailure == nil {
        progress.firstFailure = "A recording changed or became unavailable during analysis."
      }
      await report(progress)
      if director == nil && progress.saved == 0 {
        throw PlayerIssue(progress.firstFailure ?? "Check access to your music folder.")
      }
    }
    return progress
  }
}
