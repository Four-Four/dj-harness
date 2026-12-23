import Foundation

struct LibrarySoundIndex: Sendable {
  static let traits = ["energy", "bass_weight", "brightness", "rhythmic_density", "vocal_fraction"]
  private(set) var byID: [String: [String: Double]] = [:]
  private(set) var counts: [String: Int] = [:]
  private(set) var percentiles: [String: [String: Double]] = [:]
  private(set) var savedExcerpts: [String: [[String: Double]]] = [:]
  private(set) var ready = false

  private struct Record: Codable, Equatable {
    let version: RadioAnalysisCache.FileVersion
    let duration: Double
    let values: [String: Double]

    init?(_ song: Song, url: URL, version: RadioAnalysisCache.FileVersion) {
      guard let details = TrackInspection.cachedDetails(song, record: url, size: version.size),
        RadioAnalysisCache.FileVersion(url) == version
      else { return nil }
      self.version = version
      duration = song.duration
      let audio = details["four_four_audio"] as? Object
      let vocals = details["four_four_vocals"] as? Object
      let traits: [String: Double?] = [
        "energy": audio?["energy"] as? Double, "bass_weight": audio?["bassWeight"] as? Double,
        "brightness": audio?["brightness"] as? Double,
        "rhythmic_density": audio?["rhythmicDensity"] as? Double,
        "vocal_fraction": vocals?["fraction_of_track"] as? Double,
      ]
      values = traits.compactMapValues { value in
        guard let value, (0...1).contains(value) else { return nil }
        return value
      }
    }
  }

  private struct Locator: Codable, Equatable {
    let audio: RadioAnalysisCache.FileVersion
    let recordName: String

    var hasValidName: Bool {
      recordName.utf8.count == 69 && recordName.hasSuffix(".json")
        && recordName.utf8.prefix(64).allSatisfy {
          (48...57).contains($0) || (97...102).contains($0)
        }
    }
  }

  private struct Snapshot: Codable, Equatable {
    var locators: [String: Locator] = [:]
    var records: [String: Record] = [:]
  }

  // Recheck the source fingerprint and record revision. Unchanged records need no JSON parsing.
  static func load(
    _ songs: [Song], records: URL = TrackInspection.records, cache: RadioAnalysisCache? = nil
  ) throws -> Self {
    var index = Self()
    let previous =
      cache.flatMap {
        RadioAnalysisCache.read(Snapshot.self, from: $0.indexFile, maxBytes: 64 * 1024 * 1024)
      } ?? Snapshot()
    var current = Snapshot()
    let excerptFiles = Set(cache.flatMap {
      try? FileManager.default.contentsOfDirectory(atPath: $0.directory.appendingPathComponent("Excerpts").path)
    } ?? [])
    if FileManager.default.fileExists(atPath: records.path) {
      for song in songs {
        try Task.checkCancellation()
        autoreleasepool {
          let path = song.url.path
          // A link can be redirected independently of the audio. Resolve it afresh.
          let audio = cache.flatMap { _ in
            RadioAnalysisCache.FileVersion(song.url, followLinks: false)
          }
          let recordURL: URL
          if let audio, let saved = previous.locators[path], audio == saved.audio,
            saved.hasValidName
          {
            recordURL = records.appendingPathComponent(saved.recordName, isDirectory: false)
            current.locators[path] = saved
          } else {
            guard let resolved = TrackInspection.recordURL(song.url, in: records) else { return }
            recordURL = resolved
            if let audio {
              current.locators[path] = Locator(audio: audio, recordName: resolved.lastPathComponent)
            }
          }
          if !excerptFiles.isEmpty, let cache, let audio {
            let file = cache.excerptFile(recordURL.deletingPathExtension().lastPathComponent)
            if excerptFiles.contains(file.lastPathComponent) {
              index.savedExcerpts[song.id] = TrackInspection.savedExcerpts(file, version: audio)
            }
          }
          guard let version = RadioAnalysisCache.FileVersion(recordURL) else { return }
          let key = recordURL.lastPathComponent
          let record: Record
          if let saved = previous.records[key], saved.version == version,
            saved.duration == song.duration,
            saved.values.values.allSatisfy({ (0...1).contains($0) })
          {
            record = saved
          } else {
            guard let fresh = Record(song, url: recordURL, version: version) else { return }
            record = fresh
          }
          current.records[key] = record
          if !record.values.isEmpty {
            index.byID[song.id] = record.values
            for key in record.values.keys { index.counts[key, default: 0] += 1 }
          }
        }
      }
    }
    try Task.checkCancellation()
    if let cache, previous != current {
      RadioAnalysisCache.write(current, to: cache.indexFile)
    }
    for trait in traits {
      let values = index.byID.values.compactMap { $0[trait] }.sorted()
      guard !values.isEmpty else { continue }
      func value(at fraction: Double) -> Double {
        values[Int((fraction * Double(values.count - 1)).rounded())]
      }
      index.percentiles[trait] = [
        "p10": value(at: 0.1), "median": value(at: 0.5), "p90": value(at: 0.9),
      ]
    }
    index.ready = true
    return index
  }
}
