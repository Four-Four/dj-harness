import AVFoundation

struct PerformanceMoment: Codable {
  let time: Double
  let ids: [String]
  let passage: String?
  let beat: Double?
  let controls: [String]

  init(_ time: Double, _ ids: [String], _ view: DeckMonitor?, _ passage: String?) {
    self.time = RegionMap.rounded(time)
    self.ids = ids
    self.passage = passage
    beat = view.map { RegionMap.rounded($0.beat) }
    controls = view?.allParts.filter(\.active).map { c in
      func pct(_ x: Float) -> String { String(Int((x*100).rounded())) }
      var fields = ["D\(c.id)", c.title, "gain \(pct(c.gain ?? 1))",
                    "EQ \(pct(c.bands.x))/\(pct(c.bands.y))/\(pct(c.bands.z))"]
      if let stem = c.stem { fields.append(stem) }
      if let lanes = c.stemLevels { fields.append(lanes.label) }
      if let pad = c.sample { fields.append("pad \(pad.key) pitch \(pad.pitch)") }
      if c.filter != 0 { fields.append("filter \(pct(c.filter))") }
      if c.echo+c.reverb > 0 { fields.append("echo \(pct(c.echo)) room \(pct(c.reverb))") }
      if let dub = c.dub { fields.append("feedback \(pct(dub.x)) tone \(pct(dub.y))") }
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
    var frames = 0
    var points = [PerformanceMoment]()
    var protected = [Range<Int>]()
    var seconds: Double { Double(frames)/MixDeck.hz }
  }
  // A set can contain thousands of snapshots. Read those only for a
  // timeline or excerpt. Older sets acquire a summary on their first listing.
  private struct Summary: Codable {
    let id: UUID
    let date: Date
    let seconds: Double
    let tracks: Int
    let version: RadioAnalysisCache.FileVersion

    static func load(_ url: URL, show: Show? = nil) -> Self? {
      guard let version = RadioAnalysisCache.FileVersion(url,followLinks:false),
            let id = UUID(uuidString:url.deletingPathExtension().lastPathComponent) else { return nil }
      let index = url.appendingPathExtension("summary")
      if let saved = RadioAnalysisCache.read(Self.self,from:index,maxBytes:4096),
         saved.id == id, saved.version.matchesAtSamePath(version), saved.seconds.isFinite {
        return saved
      }
      guard let full = show ?? RadioAnalysisCache.read(Show.self,from:url,maxBytes:64_000_000),
            full.id == id else { return nil }
      var tracks = Set<String>()
      for point in full.points { tracks.formUnion(point.ids) }
      let row = Self(id:id,date:full.date,seconds:full.seconds,tracks:tracks.count,version:version)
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
  private var destination: URL?
  private var file: URL?
  private static func folder(_ library: URL) -> URL { library.appendingPathExtension("performances") }

  func begin(_ url: URL, library: URL?, root: URL = recordings) {
    lock.withLock {
      guard let library, url.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path else { return }
      file = url
      destination = Self.folder(library)
      show = Show(file:url.lastPathComponent)
    }
  }

  func append(_ head: Playhead, frames: Int, passage: String?) {
    lock.withLock {
      guard let first = show?.frames else { return }
      let t = Double(first)/MixDeck.hz
      let (ids,reserved) = head.presentedSources(frames:frames)
      // Record track changes immediately, and sample controls twice per second.
      let last = show?.points.last
      if last?.ids != ids || last?.passage != passage || t-(last?.time ?? 0) >= 0.48 {
        show?.points.append(PerformanceMoment(t,ids,head.decks,passage))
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
    let record = lock.withLock { () -> (Show,URL,URL)? in
      defer { show = nil; destination = nil; file = nil }
      guard success, let show, let file, let destination, show.frames > 0 else { return nil }
      return (show,file,destination)
    }
    guard let (captured,url,folder) = record else { return }
    let save: @Sendable () -> Void = {
      guard let version = RadioAnalysisCache.FileVersion(url,followLinks:false), let pcm = try? PCMReader(url),
            abs(Double(pcm.length)/pcm.processingFormat.sampleRate-captured.seconds) < 0.02 else { return }
      var copy = captured
      copy.version = version
      let path = folder.appendingPathComponent(copy.id.uuidString+".plist")
      RadioAnalysisCache.write(copy,to:path)
      _ = Summary.load(path,show:copy)
    }
    if wait { save() } else { DispatchQueue.global(qos:.utility).async(execute:save) }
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

  static func timeline(_ key: String, library: URL?, offset: Int) throws -> Object {
    guard let library, let id = UUID(uuidString:key),
          let show = RadioAnalysisCache.read(Show.self,from:folder(library).appendingPathComponent(id.uuidString+".plist"),maxBytes:64_000_000),
          show.id == id else { throw PlayerIssue("Select a listed recording.") }
    var rows = [Object]()
    var previous: PerformanceMoment?
    for point in show.points where point.ids != previous?.ids || point.passage != previous?.passage {
      var row: Object = ["at_seconds":point.time,"tracks":point.ids]
      row["passage"] = point.passage
      row["beat"] = point.beat
      rows.append(row)
      previous = point
    }
    let first = min(rows.count,max(0,offset))
    var page: Object = ["recording":key,"seconds":show.seconds,"changes":Array(rows.dropFirst(first).prefix(48))]
    if first+48 < rows.count { page["next_offset"] = first+48 }
    return page
  }

  static func read(_ key: String, library: URL?, start: Double, seconds: Int, root: URL = recordings) throws -> PerformanceWindow {
    guard let library, let id = UUID(uuidString:key), (1...12).contains(seconds), (0...86400).contains(start),
          let show = RadioAnalysisCache.read(Show.self,from:folder(library).appendingPathComponent(id.uuidString+".plist"),maxBytes:64_000_000),
          show.id == id, show.file.hasSuffix(".wav"), !show.file.contains("/"), show.seconds >= start+Double(seconds)
    else { throw PlayerIssue("Select a listed recording and an interval within it.") }
    let url = root.appendingPathComponent(show.file)
    guard let now = RadioAnalysisCache.FileVersion(url,followLinks:false), show.version?.matchesAtSamePath(now) == true else {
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
      i == 0 || moments[i-1].controls != point.controls || moments[i-1].ids != point.ids || moments[i-1].passage != point.passage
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
    let recent = bank.recent
    let request = try ReviewRequest.parse(args)
    guard let seconds = request.seconds else {
      if let id = request.recording {
        let timeline = try await Self.prepare { try PerformanceLog.timeline(id,library:library.memoryURL,offset:request.offset ?? 0) }
        return (try Director.json(timeline),nil)
      }
      var row = recent.reviewBounds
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
      let actual = try recording.map { try PerformanceLog.read($0,library:library.memoryURL,start:start ?? 0,seconds:seconds) }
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
        part:try AudioComparison.encode(actual.pcm,seconds:seconds),trackIDs:actual.ids,evidence:label) : nil
      return (try Director.json(row),clip)
    }
  }
}
