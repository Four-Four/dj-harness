import AVFoundation

struct PerformanceMoment: Codable {
  let time: Double
  let ids: [String]
  let passage: String?
  var lead: String?
  let beat: Double?
  let controls: [String]
  var vocalRoutes, strongParts: Int?
  var signals: [DeckReading]?

  init(_ time: Double, _ ids: [String], _ view: DeckMonitor?, _ passage: String?, lead: String? = nil) {
    self.lead = lead
    self.time = RegionMap.rounded(time)
    self.ids = ids
    self.passage = passage
    beat = view.map { RegionMap.rounded($0.beat) }
    if let parts = view?.allParts {
      let readings = parts.filter(\.active).compactMap(\.reading)
      signals = readings.isEmpty ? nil : readings
      let open = parts.filter { $0.active && ($0.gain ?? 1) >= 0.4 }
      strongParts = open.filter { $0.peak >= 0.12 }.count
      vocalRoutes = open.filter { $0.stem == "vocals" || ($0.stemLevels?.gains.z ?? 0) >= 0.5 }.count
    }
    controls = view?.allParts.filter(\.active).map { c in
      func pct(_ x: Float) -> String { String(Int((x*100).rounded())) }
      var fields = ["D\(c.id)", c.title, "gain \(pct(c.gain ?? 1))",
                    "EQ \(pct(c.bands.x))/\(pct(c.bands.y))/\(pct(c.bands.z))"]
      if let stem = c.stem { fields.append(stem) }
      if let lanes = c.stemLevels { fields.append(lanes.label) }
      if abs(c.rate-1) >= 0.001 { fields.append(String(format:"tempo %+.2f%%",(c.rate-1)*100)) }
      if let pad = c.sample {
        fields.append("pad \(pad.key)")
        if pad.playing {
          fields.append("pitch \(pad.pitch)")
          if let mode = pad.pitchMode { fields.append(mode) }
          if let slice = pad.sliceLabel { fields.append(slice) }
          if let groove = pad.grooveLabel { fields.append(groove) }
          if let shifts = pad.laneShifts { fields.append("pattern settings [\(shifts)]") }
        } else { fields.append("idle") }
      }
      if c.filter != 0 { fields.append("filter \(pct(c.filter))") }
      if c.echo+c.reverb > 0 { fields.append("echo \(pct(c.echo)) room \(pct(c.reverb))") }
      if let dub = c.dub { fields.append("feedback \(pct(dub.x)) tone \(pct(dub.y))") }
      if let key = c.answering { fields.append("answer D\(key)") }
      if let key = c.trigger { fields.append(String(format:"key %d duck %.1f dB",key,c.reduction)) }
      return fields.joined(separator:" ")
    } ?? []
  }
}

/// Only completed recordings made by this station are registered. The
/// director gets opaque library-scoped IDs and never supplies a file path.
final class PerformanceLog: @unchecked Sendable {
  struct Show: Codable {
    var id = UUID()
    var date = Date()
    let file: String
    var version: RadioAnalysisCache.FileVersion?
    var studio: StudioArchive.Index?
    var studioError: String?
    var frames = 0
    var points = [PerformanceMoment]()
    var protected = [Range<Int>]()
    var seconds: Double { Double(frames)/MixDeck.hz }
    var trackChanges: [PerformanceMoment] {
      var previous: PerformanceMoment?
      return points.filter { point in
        defer { previous = point }
        return previous?.ids != point.ids || previous?.passage != point.passage || previous?.lead != point.lead
      }
    }
  }
  // A set can contain thousands of snapshots. Read those only for a
  // timeline or excerpt. Older sets acquire a summary on their first listing.
  private struct Summary: Codable {
    let id: UUID
    let date: Date
    let seconds: Double
    let tracks: Int
    var file: String?
    var recordingVersion: RadioAnalysisCache.FileVersion?
    let version: RadioAnalysisCache.FileVersion

    static func load(_ url: URL, show: Show? = nil) -> Self? {
      guard let version = RadioAnalysisCache.FileVersion(url,followLinks:false),
            let id = UUID(uuidString:url.deletingPathExtension().lastPathComponent) else { return nil }
      let index = url.appendingPathExtension("summary")
      if let saved = RadioAnalysisCache.read(Self.self,from:index,maxBytes:4096),
         saved.id == id, saved.version.matchesAtSamePath(version), saved.seconds.isFinite, saved.file != nil {
        return saved
      }
      guard let full = show ?? RadioAnalysisCache.read(Show.self,from:url,maxBytes:64_000_000),
            full.id == id else { return nil }
      var tracks = Set<String>()
      for point in full.points { tracks.formUnion(point.ids) }
      let row = Self(id:id,date:full.date,seconds:full.seconds,tracks:tracks.count,
                     file:full.file,recordingVersion:full.version,version:version)
      RadioAnalysisCache.write(row,to:index)
      return row
    }
  }

  static var recordings: URL {
    FileManager.default.urls(for:.musicDirectory,in:.userDomainMask)[0]
      .appendingPathComponent(RadioIdentity.folder+" Recordings",isDirectory:true)
  }
  private let lock = NSLock()
  private var show: Show?
  private var archive: StudioArchive?
  private var destination: URL?
  private var file: URL?
  private static func folder(_ library: URL) -> URL { library.appendingPathExtension("performances") }

  func begin(_ url: URL, library: URL?, root: URL = recordings, multitrack: Bool = false) {
    lock.withLock {
      guard let library, url.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path else { return }
      file = url
      destination = Self.folder(library)
      let started = Show(file:url.lastPathComponent)
      show = started
      archive = multitrack ? StudioArchive(show:started,root:root) : nil
    }
  }

  func append(_ head: Playhead, frames: Int, passage: String?, audio: AVAudioPCMBuffer? = nil,
              taps: DeckCapture? = nil, score: DeckPassage? = nil, moves: [StudioMove] = []) {
    lock.withLock {
      guard let first = show?.frames else { return }
      let t = Double(first)/MixDeck.hz
      let (ids,reserved) = head.presentedSources(frames:frames)
      if let audio {
        archive?.submit(audio,taps:taps,head:head,first:first,protected:reserved,score:score,moves:moves)
      }
      // Record track changes immediately, and sample controls twice per second.
      let last = show?.points.last
      if last?.ids != ids || last?.lead != head.song?.id || last?.passage != passage || t-(last?.time ?? 0) >= 0.48 {
        show?.points.append(PerformanceMoment(t,ids,head.decks,passage,lead:head.song?.id))
      }
      if reserved {
        if let end = show?.protected.last?.upperBound, end == first,
           let last = show?.protected.popLast() {
          show?.protected.append(last.lowerBound..<(first+frames))
        } else {
          show?.protected.append(first..<(first+frames))
        }
      }
      show?.frames += frames
    }
  }

  func finish(success: Bool, wait: Bool = false) {
    let record = lock.withLock { () -> (Show,URL,URL,StudioArchive?)? in
      defer { show = nil; destination = nil; file = nil; archive = nil }
      guard success, let show, let file, let destination, show.frames > 0 else { return nil }
      return (show,file,destination,archive)
    }
    guard let (captured,url,folder,archive) = record else { return }
    let save: @Sendable () -> Void = {
      guard let version = RadioAnalysisCache.FileVersion(url,followLinks:false), let pcm = try? PCMReader(url),
            abs(Double(pcm.length)/pcm.processingFormat.sampleRate-captured.seconds) < 0.02 else { return }
      var copy = captured
      copy.version = version
      archive?.finish(&copy)
      let path = folder.appendingPathComponent(copy.id.uuidString+".plist")
      RadioAnalysisCache.write(copy,to:path)
      _ = Summary.load(path,show:copy)
    }
    if wait { save() } else { DispatchQueue.global(qos:.utility).async(execute:save) }
  }

  struct Entry: Identifiable, Sendable {
    let id: UUID
    let date: Date
    let seconds: Double
    let tracks: Int
    let title: String
    let available: Bool
  }

  static func entries(_ library: URL, root: URL = recordings) -> [Entry] {
    let files = (try? FileManager.default.contentsOfDirectory(at:folder(library),includingPropertiesForKeys:nil)) ?? []
    var result = [Entry]()
    for file in files where file.pathExtension == "plist" {
      if Task.isCancelled { break }
      guard let row = Summary.load(file), let name = row.file else { continue }
      let path = locate(Show(file:name,version:row.recordingVersion),root:root)
      result.append(Entry(id:row.id,date:row.date,seconds:row.seconds,tracks:row.tracks,
                          title:path?.deletingPathExtension().lastPathComponent ?? name,available:path != nil))
    }
    return result.sorted { $0.date > $1.date }
  }

  // One active recording per model turn. A request for another timestamp
  // should not decode thousands of automation snapshots a second time.
  final class IndexCache: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (URL,RadioAnalysisCache.FileVersion,Show)?
    fileprivate func find(_ url: URL, version: RadioAnalysisCache.FileVersion) -> Show? {
      lock.withLock {
        guard let last, last.0 == url, last.1 == version else { return nil }
        return last.2
      }
    }
    fileprivate func put(_ url: URL, version: RadioAnalysisCache.FileVersion, show: Show) {
      lock.withLock { last = (url,version,show) }
    }
  }

  static func load(_ id: UUID, library: URL, cache: IndexCache? = nil) -> Show? {
    let url = folder(library).appendingPathComponent(id.uuidString + ".plist")
    guard let version = RadioAnalysisCache.FileVersion(url,followLinks:false) else { return nil }
    if let saved = cache?.find(url,version:version) { return saved }
    guard let show = RadioAnalysisCache.read(Show.self,from:url,maxBytes:64_000_000), show.id == id,
          show.frames > 0, show.points.allSatisfy({ (0...show.seconds).contains($0.time) }),
          version == RadioAnalysisCache.FileVersion(url,followLinks:false) else { return nil }
    cache?.put(url,version:version,show:show)
    return show
  }

  static func list(_ library: URL?, offset: Int) -> [Object] {
    guard let library, let files = try? FileManager.default.contentsOfDirectory(at:folder(library),
      includingPropertiesForKeys:[.contentModificationDateKey]) else { return [] }
    var order = [(file:URL,date:Date)]()
    for file in files where file.pathExtension == "plist" {
      let date = try? file.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
      order.append((file,date ?? .distantPast))
    }
    order.sort { a,b in
      if a.date == b.date { return a.file.path < b.file.path }
      return a.date > b.date
    }
    let format = ISO8601DateFormatter()
    return order.dropFirst(max(0,offset)).prefix(10).compactMap { item -> Object? in
      guard let show = Summary.load(item.file) else { return nil }
      return ["recording":show.id.uuidString,"date":format.string(from:show.date),
              "seconds":RegionMap.rounded(show.seconds),"tracks":show.tracks]
    }
  }

  static func timeline(_ key: String, library: URL?, offset: Int, cache: IndexCache? = nil) throws -> Object {
    guard let library, let id = UUID(uuidString:key),
          let show = load(id,library:library,cache:cache) else { throw PlayerIssue("Select a listed recording.") }
    var rows = [Object]()
    for point in show.trackChanges {
      var row: Object = ["at_seconds":point.time,"tracks":point.ids]
      row["passage"] = point.passage
      row["beat"] = point.beat
      row["lead"] = point.lead
      rows.append(row)
    }
    let first = min(rows.count,max(0,offset))
    var page: Object = ["recording":key,"seconds":show.seconds,"changes":Array(rows.dropFirst(first).prefix(48))]
    if first+48 < rows.count { page["next_offset"] = first+48 }
    if first < rows.count, let scan = RecordingScan.cached(show,library:library) {
      let lo = first == 0 ? 0 : (rows[first]["at_seconds"] as? Double ?? 0)
      let hi = first+48 < rows.count ? (rows[first+48]["at_seconds"] as? Double ?? show.seconds) : show.seconds
      page["level_checks"] = scan.changes.filter { $0.time >= lo && $0.time < hi }.prefix(12).map(\.info)
    }
    return page
  }

  // Renames change ctime. Search only the recording directory for a unique
  // regular WAV with matching identity and modification time. Reject replacements.
  static func locate(_ show: Show, root: URL = recordings) -> URL? {
    guard let saved = show.version, show.file.hasSuffix(".wav"), !show.file.contains("/") else { return nil }
    let original = root.appendingPathComponent(show.file)
    if let now = RadioAnalysisCache.FileVersion(original,followLinks:false) {
      return saved.matchesAtSamePath(now) ? original : nil
    }
    guard !FileManager.default.fileExists(atPath: original.path),
          let files = try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil,
                                                                  options:.skipsHiddenFiles) else { return nil }
    var match: URL?
    for url in files where url.pathExtension.lowercased() == "wav" {
      guard let now = RadioAnalysisCache.FileVersion(url, followLinks:false),
            now.device == saved.device, now.inode == saved.inode, now.size == saved.size,
            now.modified == saved.modified, now.modifiedNanos == saved.modifiedNanos else { continue }
      guard match == nil else { return nil }
      match = url
    }
    return match
  }

  static func read(_ key: String, library: URL?, start: Double, seconds: Int, root: URL = recordings, cache: IndexCache? = nil) throws -> PerformanceWindow {
    guard let library, let id = UUID(uuidString:key), (1...12).contains(seconds), (0...86400).contains(start),
          let show = load(id,library:library,cache:cache), show.file.hasSuffix(".wav"), !show.file.contains("/"), show.seconds >= start+Double(seconds)
    else { throw PlayerIssue("Select a listed recording and an interval within it.") }
    guard let url = locate(show,root:root),
          let now = RadioAnalysisCache.FileVersion(url,followLinks:false) else {
      throw PlayerIssue("Recording moved or changed.")
    }
    let lo = Int((start*MixDeck.hz).rounded()), hi = lo+48000*seconds
    guard !show.protected.contains(where:{ $0.overlaps(max(0,lo-960)..<hi+960) }) else { throw PlayerIssue("Protected audio.") }
    let reader = try PCMReader(url), format = reader.processingFormat
    let n = UInt32(format.sampleRate)*UInt32(seconds)
    let buffer = try PerformanceWindow.buffer(frames:48000*seconds)
    guard let source = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:n),
          let converter = AVAudioConverter(from:format,to:buffer.format) else { throw PlayerIssue("Recording format unsupported.") }
    try reader.readExcerpt(from:Int64((start*format.sampleRate).rounded()),into:source)
    converter.primeMethod = .none
    var sent = false
    var error: NSError?
    let status = converter.convert(to:buffer,error:&error) { _,state in
      if sent { state.pointee = .endOfStream; return nil }
      state.pointee = .haveData; sent = true; return source
    }
    guard status != .error, buffer.frameLength == buffer.frameCapacity else { throw PlayerIssue("Incomplete recording excerpt.") }
    let first = show.points.lastIndex { $0.time <= start } ?? 0
    let points = Array(show.points.dropFirst(first).prefix { $0.time < start+Double(seconds) })
    guard now == RadioAnalysisCache.FileVersion(url,followLinks:false) else { throw PlayerIssue("Recording changed during review.") }
    return PerformanceWindow(pcm:buffer,start:start,ids:Array(Set(points.flatMap(\.ids))).sorted(),moments:points)
  }
}

struct PerformanceWindow {
  let pcm: AVAudioPCMBuffer
  let start: Double
  let ids: [String]
  let moments: [PerformanceMoment]
  static func buffer(frames: Int) throws -> AVAudioPCMBuffer {
    guard let format = AVAudioFormat(standardFormatWithSampleRate:MixDeck.hz,channels:2),
          let pcm = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:UInt32(frames)) else { throw PlayerIssue("Unavailable review buffer.") }
    pcm.frameLength = pcm.frameCapacity
    return pcm
  }

  func report(reference: AVAudioPCMBuffer?) throws -> Object {
    var row: Object = ["start_seconds":RegionMap.rounded(start),"tracks":ids,
                       "presented":ComparisonMeter.output(pcm),"evidence":"Master before local volume. Control snapshots in percent. Times in master seconds."]
    let changes = moments.enumerated().filter { i,point in
      i == 0 || moments[i-1].controls != point.controls || moments[i-1].ids != point.ids || moments[i-1].passage != point.passage || moments[i-1].lead != point.lead
    }.map(\.element)
    // Keep both sides of a handover when a continuous move fills the report.
    let sampled = changes.count <= 12 ? changes : (0..<12).map { changes[$0*(changes.count-1)/11] }
    row["controls"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(sampled))
    if changes.count > sampled.count { row["more_changes"] = true }
    if let reference, reference.frameLength == pcm.frameLength, let a = pcm.floatChannelData, let b = reference.floatChannelData {
      var error = 0.0
      for i in 0..<Int(pcm.frameLength) {
        for c in 0...1 { let d = Double(a[c][i]-b[c][i]); error += d*d }
      }
      row["rehearsal"] = ComparisonMeter.output(reference)
      row["difference_rms_dbfs"] = RegionAudio.db(error/Double(pcm.frameLength*2))
      row["comparison"] = "Sample difference at requested alignment. Check offsets. Resampling and live edits can change it."
    }
    return row
  }
}

// A malformed recording or time must never fall back to a clip of the live master.
// Decode JSON types explicitly because NSNumber bridges 1 to true in Swift.
private struct ReviewRequest: Decodable {
  let seconds, offset: Int?
  let listen: Bool?
  let start_seconds, beat, offset_seconds: Double?
  let recording, passage, audition_id: String?

  static func parse(_ args: Object) throws -> Self {
    let fields = ["seconds","offset","listen","start_seconds","beat","offset_seconds","recording","passage","audition_id"]
    guard args.keys.allSatisfy(fields.contains), !args.values.contains(where:{ $0 is NSNull }),
          let data = try? JSONSerialization.data(withJSONObject:args),
          let request = try? JSONDecoder().decode(Self.self,from:data),
          (request.offset ?? 0) >= 0,
          request.seconds != nil || args.keys.allSatisfy({ ["recording","offset"].contains($0) }),
          request.seconds == nil || request.offset == nil,
          request.beat == nil || request.passage != nil,
          request.offset_seconds == nil || request.audition_id != nil else {
      throw PlayerIssue("Check review fields. List with recording or offset. Specify seconds for a clip, beat for a passage and offset_seconds for an audition.")
    }
    return request
  }
}

extension PassageStudio {
  func performanceReview(_ args: Object, library: Catalog, allowance: Int, takes: [String:TransitionTake]) async throws -> (String,AudioComparison.Passage?) {
    let recent = bank.recent, cache = recordingIndex
    if let key = args["evidence_id"] {
      guard let s = key as? String, let id = UUID(uuidString:s),
            args.keys.allSatisfy({ ["evidence_id","listen"].contains($0) }),
            args["listen"] == nil || (args["listen"] as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() }) == true else {
        throw PlayerIssue("Use an evidence ID alone or with listen.")
      }
      let hear = args["listen"] as? Bool == true
      return try await Self.prepare {
        let actual: PerformanceWindow
        if let clip = recent.monitor.clip(id) { actual = clip }
        else if let url = library.memoryURL { actual = try ListenerEvidence.read(id,db:url) }
        else { throw PlayerIssue("Clip unavailable.") }
        let n = Int(actual.pcm.frameLength)/48000
        guard !hear || n <= allowance else { throw PlayerIssue("Insufficient clip allowance.") }
        var row = try actual.report(reference:nil)
        row["seconds"] = n
        let title = "Presented master · \(actual.start)s"
        let audio = hear ? AudioComparison.Passage(label:title,display:title,seconds:n,
          part:try AudioComparison.encode(actual.pcm,seconds:n),trackIDs:actual.ids,evidence:title,origin:.master(id)) : nil
        return (try Director.json(row),audio)
      }
    }
    let request = try ReviewRequest.parse(args)
    guard let seconds = request.seconds else {
      if let id = request.recording {
        let timeline = try await Self.prepare { try PerformanceLog.timeline(id,library:library.memoryURL,offset:request.offset ?? 0,cache:cache) }
        return (try Director.json(timeline),nil)
      }
      var row = recent.reviewBounds
      row["recent_handoffs"] = recent.monitor.recentHandoffs
      row["master_checks"] = recent.checks(limit:6)
      row["rehearsal_checks"] = recent.verification.recent.map(\.info)
      row["recordings"] = await Task.detached(priority:.utility) {
        PerformanceLog.list(library.memoryURL,offset:request.offset ?? 0)
      }.value
      return (try Director.json(row),nil)
    }
    let hear = request.listen == true
    guard (1...12).contains(seconds), !hear || seconds <= allowance else { throw PlayerIssue("Check review length and audio allowance.") }
    var start = request.start_seconds
    let recording = request.recording
    let passage = request.passage
    let take = request.audition_id
    guard passage == nil || take == nil else { throw PlayerIssue("Choose one reference.") }
    let score = passage.flatMap { drafts[$0] ?? recent.playedScore($0) }
    let beat = request.beat ?? 0
    if start == nil, recording == nil, let passage, request.beat != nil {
      start = try recent.presentedStart(passage,beat:beat,seconds:seconds)
    }
    return try await Self.prepare {
      let actual = try recording.map { try PerformanceLog.read($0,library:library.memoryURL,start:start ?? 0,seconds:seconds,cache:cache) }
          ?? recent.review(start:start,seconds:seconds)
      let reference: AVAudioPCMBuffer?
      if let passage {
        guard let score else { throw PlayerIssue("The reference passage \(passage.prefix(60)) expired.") }
        reference = try PassagePlayer.excerpt(score,beat:beat,seconds:seconds)
      } else if let take {
        guard let plan = takes[take], let a = library.byID[plan.from], let b = library.byID[plan.to] else {
          throw PlayerIssue("Select a pair audition from this turn.")
        }
        let bus = MixBus()
        bus.current = try MixDeck(a)
        bus.queued = try MixDeck(b)
        let offset = request.offset_seconds ?? 0
        guard (-12...plan.mix.overlap.seconds).contains(offset), plan.mix.exit+offset >= 0 else { throw PlayerIssue("Check pair offset.") }
        reference = try TransitionAudition.excerpt(bus,plan:plan.mix,offset:offset,seconds:seconds)
      } else { reference = nil }
      let row = try actual.report(reference:reference)
      let label = "Presented master \(recording ?? "recent") · \(actual.start)s"
      let clip = hear ? AudioComparison.Passage(label:label,display:label,seconds:seconds,
        part:try AudioComparison.encode(actual.pcm,seconds:seconds),trackIDs:actual.ids,evidence:label,origin:.master(nil)) : nil
      return (try Director.json(row),clip)
    }
  }
}
