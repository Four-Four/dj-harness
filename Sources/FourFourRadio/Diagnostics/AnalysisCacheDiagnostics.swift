import Foundation

extension Diagnostics {
  static func checkAnalysisCache(_ first: Song, _ replacement: Song, root: URL) throws {
    let manager = FileManager.default
    let records = root.appendingPathComponent("changing-records")
    try manager.createDirectory(at: records, withIntermediateDirectories: true)
    let cache = RadioAnalysisCache(directory: root.appendingPathComponent("radio-cache"))
    var song = first
    song.url = root.appendingPathComponent("changing-audio.caf")
    try manager.copyItem(at: first.url, to: song.url)
    song.analysis = nil
    song.bpm = nil

    func index() throws -> LibrarySoundIndex {
      try LibrarySoundIndex.load([song], records: records, cache: cache)
    }
    func inspect() throws -> Object {
      try TrackInspection.details(song, records: records, cache: cache)
    }

    let record = TrackInspection.recordURL(song.url, in: records)!
    func writeEnergy(_ energy: Double) throws {
      let analysis: Object = [
        "version": 3,
        "record": [
          "intelligence": [
            "version": 12, "energy": energy,
            "vocalRegions": [["start": 0.0, "end": 1.0]],
          ]
        ],
      ]
      try JSONSerialization.data(withJSONObject: analysis).write(to: record, options: .atomic)
    }
    try require(
      try index().byID.isEmpty, "a track without measured sound stays eligible for inspection")
    try writeEnergy(0.2)
    try require(try index().byID[song.id]?["energy"] == 0.2, "detect a newly added 4/4 record")
    let unchanged = RadioAnalysisCache.FileVersion(cache.indexFile)
    try require(
      try index().byID[song.id]?["energy"] == 0.2 && unchanged != nil
        && RadioAnalysisCache.FileVersion(cache.indexFile) == unchanged,
      "reuse an unchanged index without a write")
    try writeEnergy(0.8)
    try require(
      try index().byID[song.id]?["energy"] == 0.8, "replace stale analysis for unchanged audio")
    song.duration = 40
    try require(
      try index().byID[song.id]?["vocal_fraction"] == 0.025, "duration edits refresh vocal fraction"
    )
    try Data("incomplete".utf8).write(to: cache.indexFile, options: .atomic)
    try require(try index().byID[song.id]?["energy"] == 0.8, "rebuild a corrupt cache")
    try manager.removeItem(at: record)
    try require(try index().byID.isEmpty, "drop a deleted 4/4 record")

    let clock = ContinuousClock()
    let start = clock.now
    let fresh = try inspect()
    let measured = clock.now
    song.artist = "Updated artist"
    let reused = try inspect()
    let finished = clock.now
    let initial = fresh["sampled_audio"] as? [[String: Double]]
    try require(
      initial?.count == 3 && (reused["sampled_audio"] as? [[String: Double]]) == initial
        && fresh["local_pulse_estimate"] != nil
        && (fresh["local_pulse_estimate"] as? [String: Double])
          == (reused["local_pulse_estimate"] as? [String: Double])
        && reused["artist"] as? String == song.artist, "cached audio evidence uses current metadata"
    )
    print(
      "Finalist without a grid: first inspection \(start.duration(to: measured)), repeat \(measured.duration(to: finished))."
    )
    try writeEnergy(0.8)
    let enriched = try inspect()
    try require(
      enriched["four_four_audio"] != nil && enriched["sampled_audio"] == nil,
      "new full-track analysis takes precedence over cached excerpts")
    try manager.removeItem(at: record)
    let originalDate =
      try manager.attributesOfItem(atPath: song.url.path)[.modificationDate] as! Date
    try Data(contentsOf: replacement.url).write(to: song.url, options: .atomic)
    try manager.setAttributes([.modificationDate: originalDate], ofItemAtPath: song.url.path)
    let replaced = try inspect()["sampled_audio"] as? [[String: Double]]
    try require(
      replaced?.count == 3 && replaced != initial,
      "replacing the audio invalidates its excerpt measurements")
  }
}
