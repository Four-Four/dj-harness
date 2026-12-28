import AVFoundation
import CryptoKit
import Combine
import RadioBackend

struct RegionClock {
  let down: [Double], bpm: Double
  let placement: RadioMixPlacement.Track?
  let hasGrid, hasTempo, timed: Bool

  init(_ song: Song, _ down: [Double], _ placement: RadioMixPlacement.Track?) {
    self.down = down
    self.placement = placement
    hasGrid = down.count >= 2 && zip(down,down.dropFirst()).allSatisfy { (0.75...6.1).contains($1-$0) }
    bpm = song.bpm ?? 0
    hasTempo = (40...300).contains(bpm)
    timed = !hasGrid && placement == nil && !hasTempo
  }

  func boundary(_ n: Int) -> Double {
    if hasGrid {
      if n <= down.count { return down[n-1] }
      return down.last!+Double(n-down.count)*(down.last!-down[down.count-2])
    }
    return placement?.downbeat(n) ?? Double(n-1)*(hasTempo ? 240/bpm : 2)
  }
}

/// Each row covers two complete bars. Keep derived features only.
final class PassageIndex: @unchecked Sendable {
  struct Window: Codable {
    var start, end: Float
    var level, low, rise, voice, sustain: Float
    var attacks: UInt32
    var triad: Int8
    var confidence: Float

    init(_ mix: RegionAudio, _ voices: RegionVoices?, _ a: Double, _ middle: Double, _ b: Double) {
      start = Float(a)
      end = Float(b)
      let slice = mix.slice(a,b)
      let bands = RegionAudio.levels(slice)
      level = Float(bands.rms)
      low = Float(bands.low-bands.rms)
      rise = Float(RegionAudio.levels(mix.slice(middle,b)).rms-RegionAudio.levels(mix.slice(a,middle)).rms)
      voice = voices.map { Float(min(1,$0.seconds(a,b)/(b-a))) } ?? -1
      var votes = SIMD32<Int32>.zero
      var run = 0, longest = 0
      attacks = 0
      for bin in slice {
        if let time = bin.onset {
          let bar = time < middle ? (time-a)/(middle-a) : 1+(time-middle)/(b-middle)
          attacks |= 1 << min(31,max(0,Int((bar*16).rounded())))
        }
        run = bin.pitch != nil && !bin.attack ? run+1 : 0
        longest = max(longest,run)
        let mask = Int(bin.notes)
        guard (3...5).contains(mask.nonzeroBitCount) else { continue }
        // Rotate each candidate root to bit zero. Require the fifth
        // and exactly one third before voting for a triad.
        let rootAndFifth = 1 | (1 << 7)
        let minorThird = 1 << 3, majorThird = 1 << 4
        let repeated = mask | (mask << 12)
        for root in 0..<12 {
          let notes = repeated >> root
          guard notes & rootAndFifth == rootAndFifth else { continue }
          let third = notes & (minorThird | majorThird)
          if third == minorThird { votes[root] += 1 }
          if third == majorThird { votes[12+root] += 1 }
        }
      }
      let best = votes.max()
      triad = Int8((0..<24).first { votes[$0] == best } ?? 0)
      confidence = Float(best)/Float(max(1,slice.count))
      sustain = Float(longest)/Float(max(1,slice.count))
    }
  }
  typealias Version = RadioAnalysisCache.FileVersion
  struct Source: Codable, Equatable {
    let audio: Version
    let analysis, stem, voices, placement: Version?
    let tempo: String
  }
  struct Record: Codable {
    let source: Source
    let grid: String
    let rows: [Window]

    // The plist may be readable even if a measurement is NaN or too
    // large to convert to the integer values used in search results.
    var valid: Bool {
      var previous: Float = 0
      for w in rows {
        guard w.start >= previous, w.start < w.end, w.end.isFinite,
              (-100...400).contains(w.level), (-500...500).contains(w.low),
              (-500...500).contains(w.rise), (-1...1).contains(w.voice),
              (0...1).contains(w.sustain), (0...1).contains(w.confidence), (0..<24).contains(w.triad)
        else { return false }
        previous = w.end
      }
      return !rows.isEmpty
    }
  }

  private let lock = NSLock()
  private var data = [String:Record]()
  // The normal inventory pass already resolves available stems. Keep only
  // names here. Open the current version again before measuring a phrase.
  private var parts = [String:Set<String>]()
  var prepared: [String:Set<String>] { lock.withLock { parts } }

  func updateStems(_ id: String, files: [String:URL]) {
    let names = Set(files.keys)
    lock.withLock { parts[id] = names.isEmpty ? nil : names }
  }
  var records: [String:Record] { lock.withLock { data } }
  var count: Int { lock.withLock { data.count } }

  static func local(_ url: URL) -> Bool {
    guard url.isFileURL, let values = try? url.resourceValues(forKeys:[
      .volumeIsLocalKey,.isUbiquitousItemKey,.ubiquitousItemDownloadingStatusKey,.isRegularFileKey]),
      values.isRegularFile == true, values.volumeIsLocal == true,
      values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus != .notDownloaded else { return false }
    // File Provider can expose a dataless placeholder outside iCloud Drive.
    var info = stat()
    return stat(url.path,&info) == 0 && info.st_flags & UInt32(SF_DATALESS) == 0
  }

  @discardableResult
  func load(_ song: Song, cache: URL?, cachedOnly: Bool) throws -> Bool {
    try Task.checkCancellation()
    guard Self.local(song.url), let version = Version(song.url) else {
      lock.withLock { data[song.id] = nil; parts[song.id] = nil }
      return false
    }
    let stems = RadioStems.available(song.url)
    updateStems(song.id,files:stems)
    let vocal = stems["vocals"].flatMap { Self.local($0) ? $0 : nil }
    let analysis = song.analysis.flatMap { Self.local($0) ? $0 : nil }
    let notes = TrackInspection.recordURL(song.url,in:TrackInspection.records)
    let source = Source(audio:version,analysis:analysis.flatMap { Version($0) },
                        stem:vocal.flatMap { Version($0) },voices:notes.flatMap { Version($0) },
                        placement:RadioPlacementInput.cacheURL(for:notes).flatMap { Version($0) },
                        tempo:"\(song.bpm ?? 0)|\(song.tempoMarks)")
    if lock.withLock({ data[song.id]?.source == source }) { return true }
    lock.withLock { data[song.id] = nil }
    let key = SHA256.hash(data:Data(song.id.utf8)).map { String(format:"%02x",$0) }.joined()
    let path = cache?.appendingPathComponent(key+".plist")
    if let path, let existing = RadioAnalysisCache.read(Record.self,from:path,maxBytes:4_000_000),
       existing.source == source, existing.valid {
      lock.withLock { data[song.id] = existing }
      return true
    }
    if cachedOnly { return false }
    var localSong = song
    localSong.analysis = analysis
    let file = try PCMReader(song.url)
    let duration = Double(file.length)/file.processingFormat.sampleRate
    let grid = BeatAnalysis.grid(for:localSong)
    let placement = try? RadioPlacementInput(song:localSong,duration:duration,beats:grid).prepare(cachedOnly:true)
    let clock = RegionClock(song,grid.filter(\.downbeat).map(\.time),placement)
    let spans = RegionVoices.from(song,placement:placement)
    let reader = vocal.flatMap { try? PCMReader($0) }.flatMap {
      abs(Double($0.length)/$0.processingFormat.sampleRate-duration) <= 0.05 ? $0 : nil
    }
    var rows = [Window](), bar = 1
    while bar < 100000 {
      let a = max(0,clock.boundary(bar))
      var last = bar
      while last < bar+128 {
        let b = clock.boundary(last+2)
        guard b <= duration+0.001, b > clock.boundary(last), b-a < 390 else { break }
        last += 2
      }
      guard last > bar else { break }
      let b = min(duration,clock.boundary(last))
      let mix = try RegionAudio(file,start:a,end:b,tonal:true)
      var voices = spans
      if let reader, let lane = try? RegionAudio(reader,start:a,end:b) {
        voices = RegionVoices(spans:lane.vocalSpans,source:"vocal stem")
      }
      while bar < last {
        let start = max(a,clock.boundary(bar)), mid = clock.boundary(bar+1), end = min(b,clock.boundary(bar+2))
        guard start < mid, mid < end else { throw PlayerIssue("Invalid bar grid.") }
        rows.append(Window(mix,voices,start,mid,end))
        bar += 2
      }
    }
    try Task.checkCancellation()
    guard !rows.isEmpty, Version(song.url) == version else { return false }
    let timing = clock.hasGrid ? "grid" : placement != nil ? "analysis" : clock.timed ? "2s units" : "estimated BPM grid"
    let record = Record(source:source,grid:timing,rows:rows)
    guard record.valid else { return false }
    if let path { RadioAnalysisCache.write(record,to:path) }
    lock.withLock { data[song.id] = record }
    return true
  }
}

@MainActor final class PassageScan: ObservableObject {
  private let defaults: UserDefaults
  private var task: Task<Void,Never>?
  private var catalog = Catalog([])
  @Published private(set) var status = "Waiting for library"
  @Published private(set) var readyTracks = 0
  func refreshStems(_ song: Song, files: [String:URL]) {
    guard catalog.byID[song.id]?.url == song.url else { return }
    catalog.passageIndex.updateStems(song.id,files:files)
    readyTracks = catalog.passageIndex.prepared.count
  }
  @Published var enabled: Bool {
    didSet {
      defaults.set(enabled,forKey:"indexPassages")
      set(catalog)
    }
  }
  init(_ d: UserDefaults) {
    defaults = d
    enabled = d.object(forKey:"indexPassages") as? Bool ?? true
  }
  deinit { task?.cancel() }
  func set(_ library: Catalog) {
    task?.cancel()
    catalog = library
    readyTracks = library.passageIndex.prepared.count
    let songs = library.songs, index = library.passageIndex
    let cache = library.analysisCache?.directory.appendingPathComponent("Passages-v1")
    guard !songs.isEmpty else { status = "Waiting for library"; return }
    let scan = enabled
    status = "Loading saved passages"
    task = Task.detached(priority:.background) { [weak self] in
      var todo = [Song]()
      for cached in [true,false] {
        if !cached && !scan { break }
        let batch = cached ? songs : todo
        var last = Date.distantPast
        for song in batch {
          if Task.isCancelled { return }
          let loaded = autoreleasepool { (try? index.load(song,cache:cache,cachedOnly:cached)) == true }
          if !loaded && cached { todo.append(song) }
          if Date().timeIntervalSince(last) >= 1 {
            last = Date()
            let progress = "\(index.count) of \(songs.count) tracks · " + (cached ? "Loading" : "Analysing locally")
            await self?.update(progress)
          }
          // Yield after decoding a track. Missing and cloud-only files
          // should not each add 40 ms to a pass over a large library.
          if !cached && loaded { try? await Task.sleep(for:.milliseconds(40)) }
        }
      }
      let missing = songs.count-index.count
      let suffix = scan ? (missing > 0 ? " · \(missing) skipped" : "") : " · Paused"
      await self?.update("\(index.count) of \(songs.count) tracks"+suffix)
    }
  }
  private func update(_ text: String) {
    guard !Task.isCancelled else { return }
    status = text
    readyTracks = catalog.passageIndex.prepared.count
  }
}
