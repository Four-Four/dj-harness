import Foundation
import RadioBackend

struct RadioPlacementInput: Sendable {
  let song: Song
  let duration: Double
  let beats: [Beat]

  static func cacheURL(for record: URL?, in directory: URL = RadioAnalysisCache.forLibrary("MixPoints").directory) -> URL? {
    record.map { directory.appendingPathComponent($0.deletingPathExtension().lastPathComponent + ".plist") }
  }

  func prepare(cachedOnly: Bool = false, records: URL = TrackInspection.records,
               cacheDirectory: URL = RadioAnalysisCache.forLibrary("MixPoints").directory) throws -> RadioMixPlacement.Track? {
    let record = TrackInspection.recordURL(song.url, in: records)
    let cache = Self.cacheURL(for:record,in:cacheDirectory)
    let first = beats.firstIndex(where: \.downbeat)
    let hasMeter = first.map { start in
      beats.indices.allSatisfy { beats[$0].downbeat == (($0 - start).isMultiple(of: 4)) }
    } ?? false
    return try RadioMixPlacement.prepare(url: song.url, id: song.id, title: song.title,
      genre: song.genre, key: song.key, bpm: song.bpm, duration: duration,
      beatTimes: hasMeter ? beats.map(\.time) : [], firstDownbeat: hasMeter ? first : nil,
      mixerRecord: record, radioCache: cache, cachedOnly: cachedOnly)
  }
}

/// The DJ and the mix planner can request the same playing deck at once.
/// Share its grid, cached result and cold analysis. Cancel the worker only when its last user leaves.
actor RadioTrackPreparation {
  private let input: RadioPlacementInput
  private(set) var result: RadioMixPlacement.Track?
  private var work: Task<RadioMixPlacement.Track?, Error>?
  private var users = Set<UUID>()

  init(_ input: RadioPlacementInput) { self.input = input }

  func prepared() async throws -> RadioMixPlacement.Track? {
    try Task.checkCancellation()
    if let result { return result }
    let job: Task<RadioMixPlacement.Track?, Error>
    if let work {
      job = work
    } else {
      job = Task.detached(priority: .utility) { [input] in
        try Task.checkCancellation()
        return try input.prepare()
      }
      work = job
    }
    let user = UUID()
    users.insert(user)
    defer { release(user) }
    let value = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: {
      Task { await self.release(user) }
    })
    try Task.checkCancellation()
    result = value
    return value
  }

  private func release(_ user: UUID) {
    guard users.remove(user) != nil, users.isEmpty else { return }
    work?.cancel()
    work = nil
  }
}

enum MixPointStatus: Equatable {
  case idle, searching, endBlend, reservedOpening
  case ready(exit: Double, entry: Double, bars: Int)
  case bounded(exit: Double, entry: Double, late: Bool)

  init(_ points: RadioMixPlacement.Points) {
    self = .ready(exit: points.exit, entry: points.entry, bars: points.bars)
  }

  func label(at position: Double, compact: Bool = false) -> String? {
    switch self {
    case .idle: nil
    case .reservedOpening: "Planning first mix…"
    case .searching: "Finding mix points…"
    case .endBlend: "End blend"
    case let .bounded(exit, _, _): "Short · Out in " + radioTime(ceil(max(0, exit - position)))
    case let .ready(exit, entry, _):
      "Out in " + radioTime(ceil(max(0, exit - position))) + (compact ? "" : " · In at " + radioTime(entry))
    }
  }

  var help: String {
    switch self {
    case .idle: ""
    case .reservedOpening: "The DJ has reserved the next track and can still arrange the first transition."
    case .searching: "Choosing an exit and entry for this pair."
    case .endBlend: "No suitable phrase overlap was found. Playback will blend near the end."
    case let .bounded(exit, entry, late):
      (late ? "The requested finish has passed. " : "") +
        "Short handover near " + radioTime(exit) + ". Incoming cue at or after " + radioTime(entry) +
        ". No long phrase overlap is scheduled."
    case let .ready(exit, entry, bars): "Planned exit at " + radioTime(exit) + " with a " + String(bars) + "-bar overlap. Incoming cue at " + radioTime(entry) + "."
    }
  }
}

// Read-only queries on the selection task. A preview must never start a cold
// waveform analysis or install a plan on a playing deck.
struct TransitionPreview {
  private var cache: [String: RadioMixPlacement.Track] = [:]
  private var checked = Set<String>()

  private mutating func cached(_ song: Song) -> RadioMixPlacement.Track? {
    if !checked.insert(song.id).inserted { return cache[song.id] }
    let input = RadioPlacementInput(song: song, duration: song.duration, beats: BeatAnalysis.grid(for: song))
    let track = try? input.prepare(cachedOnly: true)
    if let track {
      if cache.count >= 8, let first = cache.keys.first { cache.removeValue(forKey: first) }
      cache[song.id] = track
    }
    return track
  }

  mutating func check(from: Song, to: Song, live: Playhead?, enabled: Bool,
                      scheduled: MixPointStatus) -> Object {
    var result: Object = ["from": from.id, "to": to.id, "mix_points_enabled": enabled,
                          "handover_options": ["automatic", "fade", "cut"]]
    if let a = live?.bpm ?? from.bpm, let b = to.bpm, a > 0, b > 0, (a / b).isFinite {
      result["estimated_speed_ratio"] = a / b
      result["within_tempo_range"] = (0.94...1.06).contains(a / b)
    }
    // A preview remains read-only. Only the planner and the audition worker
    // decode audio. Keep this track estimate distinct from verified regions.
    func trackOffset(_ song: Song) -> Double? {
      let input = TimingSource(song,beats:BeatAnalysis.grid(for:song),duration:song.duration)
      return BeatTiming.cached(input)?.offsetMS
    }
    if let a = trackOffset(from), let b = trackOffset(to) {
      result["cached_attack_offsets_ms"] = ["out":a,"in":b]
    }
    let window = from.mixIntent.window(into: to.mixIntent)
    if enabled && window.latestFinish <= (live?.position ?? 0) {
      result["basis"] = "exit deadline has passed"
      result["status"] = "revise timing"
    } else if case let .ready(exit, entry, bars) = scheduled {
      result["basis"] = "scheduled"
      result["exit_seconds"] = exit
      result["entry_seconds"] = entry
      result["bars"] = bars
    } else if enabled, let source = cached(from), let destination = cached(to) {
      let start = live?.position ?? from.mixIntent.enterAfter ?? 0
      guard let points = try? RadioMixPlacement.choose(from: source, position: start,
                soloStart: live?.soloStart ?? start, to: destination, id: to.id, window: window) else {
        result["basis"] = "cached analysis"
        result["status"] = "No safe phrase overlap fits. Revise timing or keep the pair for a shorter handover."
        return result
      }
      result["basis"] = "cached phrase preview, subject to playhead movement"
      result["exit_seconds"] = points.exit
      result["entry_seconds"] = points.entry
      result["bars"] = points.bars
      result["grid_rate_ratio"] = points.rateRatio
      result["exit_finished_seconds"] = points.exit + points.sourceSpan
      result["entry_finished_seconds"] = points.entry + points.sourceSpan * points.rateRatio
    } else {
      result["basis"] = "tempo only, beat alignment unknown"
      result["status"] = enabled ? "Unverified until both tracks are prepared." : "Mix points are off."
    }
    if let bars = result["bars"] as? Int, let requested = window.preferredBars {
      result["preferred_length_met"] = requested == bars
    }
    return result
  }
}
