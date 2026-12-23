import SwiftUI

/// Owned by the station. The controls can disappear while a job uses its own snapshot.
@MainActor final class AnalysisSettings: ObservableObject {
  private let defaults: UserDefaults
  private static let requestRange = 1...(Int.max / 100)
  static let audioLimits = [0, 30, 120, 600, 1_800, 3_600]
  static let batchSizes = [10, 100, 500, Int.max]

  // Keep an unfinished request across pane changes without saving prompts to preferences.
  @Published var direction = ""
  @Published var requests: String {
    didSet {
      if let value = requestCount { defaults.set(value, forKey: "analysisMaximumRequests") }
    }
  }
  @Published var audioSeconds: Int {
    didSet { defaults.set(audioSeconds, forKey: "analysisClipSeconds") }
  }
  @Published var webSearch: Bool {
    didSet { defaults.set(webSearch, forKey: "analysisWebSearch") }
  }
  @Published var batchSize: Int {
    didSet { defaults.set(batchSize, forKey: "analysisBatchSize") }
  }

  init(defaults: UserDefaults) {
    self.defaults = defaults
    let maximum = defaults.integer(forKey: "analysisMaximumRequests")
    requests = String(Self.requestRange.contains(maximum) ? maximum : LibraryExploration.Options().replies)
    let clips = defaults.integer(forKey: "analysisClipSeconds")
    audioSeconds = Self.audioLimits.contains(clips) ? clips : 0
    webSearch = defaults.bool(forKey: "analysisWebSearch")
    let size = defaults.integer(forKey: "analysisBatchSize")
    batchSize = Self.batchSizes.contains(size) ? size : 100
  }

  private var requestCount: Int? {
    guard let value = Int(requests), Self.requestRange.contains(value) else { return nil }
    return value
  }

  func options(canSendClips: Bool) -> LibraryExploration.Options {
    .init(direction: direction.trimmingCharacters(in: .whitespacesAndNewlines),
          replies: requestCount ?? 0,
          audioSeconds: canSendClips && Self.audioLimits.contains(audioSeconds) ? audioSeconds : 0,
          webSearch: webSearch)
  }
}
