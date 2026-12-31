import AVFoundation

/// Bounded, turn-local cache. A draft ID identifies an immutable resolved score.
/// Isolated parts and live edits never populate the whole-mix comparison.
final class RehearsalChecks {
  struct Take {
    let id: String
    let beat: Double
    let seconds: Int
    let pcm: AVAudioPCMBuffer
    let attacks, layers: Object
    var comparison: Object?

    static func render(_ score: DeckPassage, beat: Double, seconds: Int, monitor: PartMonitor?, compare: Bool = false) throws -> Take {
      guard (0...Double(score.draft.length)).contains(beat), (1...12).contains(seconds) else {
        throw PlayerIssue("Check the passage beat and window length.")
      }
      let start = Int((beat*score.beat*MixDeck.hz).rounded())
      let review = AttackReview(start:start,count:seconds*Int(MixDeck.hz),period:score.beat*MixDeck.hz)
      let layers = LayerReview(start:start,count:seconds*Int(MixDeck.hz),period:score.beat*MixDeck.hz,parts:score.clips.count)
      review.layers = layers
      if compare { review.comparison = ComparisonMeter(start:start,seconds:seconds) }
      let pcm = try PassagePlayer.excerpt(score,beat:beat,seconds:seconds,review:review,monitor:monitor)
      try review.comparison?.passage(score)
      var report = review.report
      report["deck_signals"] = review.deckEvidence
      return Take(id:score.name,beat:beat,seconds:seconds,pcm:pcm,attacks:report,layers:layers.report,
                  comparison:review.comparison?.report)
    }
  }

  private var cache = [Take]()
  func references(for score: DeckPassage) -> [PlaybackReference] {
    cache.filter { $0.id == score.name }.map { PlaybackReference($0,period:score.beat) }
  }
  private func store(_ take: Take) {
    cache.removeAll { $0.id == take.id && $0.beat == take.beat && $0.seconds == take.seconds }
    cache.append(take)
    if cache.count > 4 { cache.removeFirst() }
  }

  func take(_ score: DeckPassage, beat: Double, seconds: Int, monitor: PartMonitor?, compare: Bool = false) async throws -> Take {
    if monitor == nil, let cached = cache.last(where: {
      $0.id == score.name && $0.beat == beat && $0.seconds == seconds && (!compare || $0.comparison != nil)
    }) {
      store(cached)
      return cached
    }
    let value = try await PassageStudio.prepare { try Take.render(score,beat:beat,seconds:seconds,monitor:monitor,compare:compare) }
    if monitor == nil { store(value) }
    return value
  }

  func verify(_ score: DeckPassage, base: DeckPassage) async throws -> Object? {
    guard let prior = cache.last(where: { $0.id == base.name }), base.name != score.name else { return nil }
    var data: Object = ["reference":base.name, "beat":prior.beat, "seconds":prior.seconds,
                        "scope":"local full mix, this window only"]
    guard base.bpm == score.bpm, (Double(score.draft.length)-prior.beat)*score.beat >= Double(prior.seconds) else {
      data["status"] = "Tempo or length changed. Select a new listening window."
      return data
    }
    do {
      let revised = try await take(score,beat:prior.beat,seconds:prior.seconds,monitor:nil)
      let result = try await PassageStudio.prepare {
        try PerformanceWindow(pcm:revised.pcm,start:0,ids:[],moments:[]).report(reference:prior.pcm)
      }
      let diff = result["difference_rms_dbfs"] as? Double
      data["difference_rms_dbfs"] = diff
      data["status"] = (diff ?? 0) <= -99.9 ? "no measurable difference" : "changed"
      data["multiple_attacks"] = revised.attacks["beats_with_multiple_attacks"]
      data["previous_multiple_attacks"] = prior.attacks["beats_with_multiple_attacks"]
      data["peak_dbfs"] = (result["presented"] as? Object)?["peak_dbfs"]
    } catch {
      try Task.checkCancellation()
      data["status"] = "Comparison unavailable. Select another window."
    }
    return data
  }
}
