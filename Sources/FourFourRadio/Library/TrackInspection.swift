import AVFoundation
import CryptoKit

/// Read-only adapter for 4/4's v3 record envelope. The lookup includes the file
/// path, size and modification time, using TrackAnalysisDatabase's fingerprint.
enum TrackInspection {
  static var records: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("FourFour/TrackAnalysisDatabase.json.records", isDirectory: true)
  }

  static func recordURL(_ audio: URL, in directory: URL) -> URL? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: audio.path),
      let size = attributes[.size] as? NSNumber, let date = attributes[.modificationDate] as? Date
    else { return nil }
    let signature = [
      audio.standardizedFileURL.resolvingSymlinksInPath().path,
      String(size.int64Value), String(date.timeIntervalSince1970),
    ].joined(separator: "|")
    let digits = Array("0123456789abcdef".utf8)
    var hex: [UInt8] = []
    hex.reserveCapacity(64)
    for byte in SHA256.hash(data: Data(signature.utf8)) {
      hex.append(digits[Int(byte >> 4)])
      hex.append(digits[Int(byte & 15)])
    }
    return directory.appendingPathComponent(
      String(decoding: hex, as: UTF8.self) + ".json", isDirectory: false)
  }

  private struct LocalMeasurements: Codable, Equatable {
    let audio: RadioAnalysisCache.FileVersion
    var excerpts: [[String: Double]]?
    // Empty means the pulse detector ran and found no reliable beat.
    var pulse: [String: Double]?
  }

  static func savedExcerpts(_ url: URL, version: RadioAnalysisCache.FileVersion) -> [[String: Double]]? {
    guard let record = RadioAnalysisCache.read(LocalMeasurements.self, from: url, maxBytes: 32_768),
          record.audio.matchesAtSamePath(version) else { return nil }
    return record.excerpts
  }

  static func details(
    _ song: Song, records directory: URL = records, cache: RadioAnalysisCache? = nil
  ) throws -> Object {
    var detail = song.metadata
    let record = recordURL(song.url, in: directory)
    if let record, let version = RadioAnalysisCache.FileVersion(record),
      let features = cachedDetails(song, record: record, size: version.size)
    {
      detail.merge(features) { _, value in value }
    }
    let beats = BeatAnalysis.grid(for: song)
    if let first = beats.first, let last = beats.last {
      detail["rekordbox_grid"] =
        [
          "first_beat_seconds": first.time, "first_bpm": first.bpm, "last_bpm": last.bpm,
          "lowest_bpm": beats.map(\.bpm).min()!, "highest_bpm": beats.map(\.bpm).max()!,
          "beat_markers": beats.count,
        ] as Object
    }
    let needsPulse = beats.isEmpty && song.bpm == nil
    let needsExcerpts = detail["four_four_audio"] == nil
    guard needsPulse || needsExcerpts else { return detail }

    let cacheFile = record.flatMap {
      cache?.excerptFile($0.deletingPathExtension().lastPathComponent)
    }
    let audioVersion = cacheFile.flatMap { _ in RadioAnalysisCache.FileVersion(song.url) }
    let stored = cacheFile.flatMap {
      RadioAnalysisCache.read(LocalMeasurements.self, from: $0, maxBytes: 32_768)
    }
    var measurements = audioVersion.map { version in
      if let stored, stored.audio.matchesAtSamePath(version) { return stored }
      return LocalMeasurements(audio: version)
    }
    if needsPulse {
      var pulse = measurements?.pulse
      if pulse == nil, let file = try? PCMReader(song.url) {
        let duration = Double(file.length) / file.processingFormat.sampleRate
        let start = max(0, duration / 2 - 9)
        if let beats = try? BeatAnalysis.pulse(file, at: start, hint: nil) {
          pulse =
            beats.first.map { ["bpm": $0.bpm, "sample_start_seconds": rounded(start)] } ?? [:]
          measurements?.pulse = pulse
        }
      }
      if let pulse, !pulse.isEmpty { detail["local_pulse_estimate"] = pulse }
    }
    if needsExcerpts {
      do {
        let excerpts = try measurements?.excerpts ?? sample(song.url)
        detail["sampled_audio"] = excerpts
        measurements?.excerpts = excerpts
      } catch is CancellationError { throw CancellationError() } catch {
        detail["sampled_audio_status"] = "unavailable"
      }
    }
    try Task.checkCancellation()
    if let cacheFile, let measurements, measurements != stored,
      measurements.pulse != nil || measurements.excerpts != nil,
      RadioAnalysisCache.FileVersion(song.url) == measurements.audio
    {
      RadioAnalysisCache.write(measurements, to: cacheFile)
    }
    return detail
  }

  static func analysisRecord(_ url: URL, size: Int64) -> Object? {
    guard (1...16_777_216).contains(size), let file = try? FileHandle(forReadingFrom: url)
    else { return nil }
    defer { try? file.close() }
    guard let data = try? file.read(upToCount: Int(size) + 1), data.count == Int(size),
      let envelope = try? JSONSerialization.jsonObject(with: data) as? Object,
      envelope["version"] as? Int == 3, let record = envelope["record"] as? Object
    else { return nil }
    return record
  }

  static func cachedDetails(_ song: Song, record url: URL, size: Int64) -> Object? {
    guard let record = analysisRecord(url,size:size) else { return nil }
    var detail: Object = [:]
    if let key = record["musicalKey"] as? Object, let name = key["camelot"] as? String {
      detail["four_four_key"] = ["camelot": name, "confidence": key["confidence"] ?? NSNull()]
    }
    if let phrases = record["phrases"] as? Object, record["phraseGridVersion"] as? Int == 9,
      let sections = phrases["sections"] as? [Object]
    {
      detail["four_four_arrangement"] = sections.prefix(48).compactMap { section -> Object? in
        guard let kind = section["kind"] as? String, let start = section["start"] as? Double
        else { return nil }
        return ["section": kind, "start_seconds": start.rounded()]
      }
      detail["four_four_arrangement_confidence"] = phrases["confidence"]
    }
    let storedAudio = record["intelligence"] as? Object
    let currentAudio = storedAudio?["version"] as? Int == 12 ? storedAudio : nil
    if let audio = currentAudio {
      var metrics: Object = [:]
      for key in [
        "energy", "bassWeight", "brightness", "rhythmicDensity", "dynamicRange", "loudnessDBFS",
      ] {
        if let value = audio[key] as? Double { metrics[key] = rounded(value) }
      }
      if !metrics.isEmpty { detail["four_four_audio"] = metrics }
    }
    if let evidence = vocalEvidence(record,song:song) {
      let voiced = evidence.voices.seconds(0,evidence.duration)
      detail["four_four_vocals"] = ["fraction_of_track":min(1,voiced/evidence.duration),
                                    "source":evidence.voices.source] as Object
    }
    return detail
  }

  // Stem evidence can outlive the rest of an analysis record.
  static func vocalEvidence(_ record: Object, song: Song) -> (voices: RegionVoices, duration: Double)? {
    let audio = record["intelligence"] as? Object
    let currentAudio = audio?["version"] as? Int == 12 ? audio : nil
    let stem = (record["stemVocalEvidence"] ?? currentAudio?["stemVocalEvidence"]) as? Object
    let stemRegions = stem?["version"] as? Int == 1 ? stem?["regions"] as? [Object] : nil
    let duration = stemRegions != nil ? (stem?["duration"] as? Double ?? song.duration) : song.duration
    guard duration > 0, let regions = stemRegions ?? currentAudio?["vocalRegions"] as? [Object] else { return nil }
    var spans = [Range<Double>]()
    for region in regions {
      guard let start = region["start"] as? Double, let end = region["end"] as? Double,
            start >= (spans.last?.upperBound ?? 0), end > start, start < duration else { return nil }
      spans.append(start..<min(end,duration))
    }
    return (RegionVoices(spans:spans,source:stemRegions == nil ? "4/4 voice analysis" : "separated vocal stem"),duration)
  }

  private static func rounded(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }

  static let samplePositions = [0.1, 0.5, 0.9]
  static func sample(_ url: URL) throws -> [[String: Double]] {
    let file = try PCMReader(url)
    let rate = file.processingFormat.sampleRate
    let frames = min(file.length, Int64(rate * 4))
    guard
      let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(frames))
    else {
      throw PlayerIssue("Could not allocate audio samples.")
    }
    let fractions = file.length >= 3 * frames ? samplePositions : [0.5]
    let channels = Int(file.processingFormat.channelCount)
    let alpha = 1 - exp(-2 * Double.pi * 180 / rate)
    let trebleAlpha = 1 - exp(-2 * Double.pi * 3000 / rate)
    let block = Int(rate * 0.02)
    return try fractions.map { fraction in
      try Task.checkCancellation()
      let start = max(
        0, min(file.length - frames, Int64(Double(file.length) * fraction) - frames / 2))
      try file.readExcerpt(from: start, into: buffer)
      guard let x = buffer.floatChannelData, buffer.frameLength > 0 else {
        throw PlayerIssue("Empty excerpt.")
      }
      var total = 0.0
      var bass = 0.0
      var treble = 0.0
      var side = 0.0
      var blockPower = 0.0
      var levels: [Double] = []
      var low = [Double](repeating: 0, count: channels)
      var mid = low
      for i in 0..<Int(buffer.frameLength) {
        if channels == 2 {
          let difference = Double(x[0][i]) - Double(x[1][i])
          side += difference * difference / 2
        }
        for c in 0..<channels {
          let value = Double(x[c][i])
          guard value.isFinite else { throw PlayerIssue("Invalid sample.") }
          low[c] += alpha * (value - low[c])
          mid[c] += trebleAlpha * (value - mid[c])
          treble += (value - mid[c]) * (value - mid[c])
          let energy = value * value
          total += energy
          bass += low[c] * low[c]
          blockPower += energy
        }
        if (i + 1).isMultiple(of: block) {
          levels.append(10 * log10(max(1e-12, blockPower / Double(block * channels))))
          blockPower = 0
        }
      }
      let seconds = Double(buffer.frameLength) / rate
      var row: [String: Double] = [
        "start_seconds": rounded(Double(start) / rate), "length_seconds": rounded(seconds),
        "rms_dbfs": rounded(
          10 * log10(max(1e-12, total / Double(Int(buffer.frameLength) * channels)))),
      ]
      if total > 1e-9 {
        row["low_band_power_fraction_180hz"] = rounded(min(1, bass / total))
        row["high_band_power_fraction_3khz"] = rounded(min(1, treble / total))
        row["side_power_fraction"] = rounded(min(1, side / total))
      }
      if levels.count > 1 {
        let rises = zip(levels, levels.dropFirst()).filter { $1 > -50 && $1 - $0 >= 4 }.count
        row["level_rises_per_second"] = rounded(Double(rises) / seconds)
        let sorted = levels.sorted()
        row["level_spread_db_p90_p10"] = rounded(
          sorted[sorted.count * 9 / 10] - sorted[sorted.count / 10])
      }
      return row
    }
  }
}
