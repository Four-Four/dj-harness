import Foundation

/// Store automation and verified source references. Never encode a decoder,
/// provider response, local path or rendered third-deck loop.
struct SavedHandover: Codable {
  let from, to: String
  let exit, entry, rate, duration, bassOut, bassIn: Double
  let beats: Int
  let matched: Bool
  let style: RadioHandover
  let arrangement: MixArrangement
  let bars: Int?
  let timing: TimingReport?
  let lock: BeatLock?
  let fx: [TransitionFX]
  let loop: LoopRequest?

  init(_ take: TransitionTake) {
    let p = take.mix.overlap
    from = take.from; to = take.to
    exit = take.mix.exit; entry = p.entry; rate = p.rate; duration = p.seconds
    bassOut = p.bassOut; bassIn = p.bassIn; beats = p.beats; matched = p.matched
    style = p.style; arrangement = p.arrangement; bars = take.mix.bars
    lock = p.beatLock; fx = p.fx; loop = p.loop?.request; timing = take.mix.timing
  }
  var ids: [String] { [from,to] + (loop.map { [$0.id] } ?? []) }

  func restore(_ songs: [String:Song]) throws -> TransitionTake {
    // Library durations may be missing or rounded to whole seconds.
    func length(_ song: Song) throws -> Double {
      let file = try PCMReader(song.url)
      return Double(file.length)/file.processingFormat.sampleRate
    }
    try TransitionFX.validate(fx,loop:loop != nil)
    guard let a = songs[from], let b = songs[to], from != to,
          beats >= 0, (bars ?? 0) >= 0,
          lock.map({ $0.first.isFinite && $0.period.isFinite && $0.period > 0 }) ?? true,
          (0.94...1.06).contains(rate), (0.001...360).contains(duration), exit >= 0, entry >= 0,
          exit + duration <= (try length(a))+0.05,
          entry+(style == .automatic ? rate*duration : 0) <= (try length(b))+0.05,
          (0.2...0.8).contains(bassOut), (0.5...0.95).contains(bassIn), bassOut <= bassIn else {
      throw PlayerIssue("Check the source versions, durations and cues before reusing this pair.")
    }
    var plan = ScheduledMix(exit:exit,overlap:Overlap(delay:0,entry:entry,rate:rate,seconds:duration,matched:matched,
      style:style,bassOut:bassOut,bassIn:bassIn,beats:beats,beatLock:lock,arrangement:arrangement,fx:fx),bars:bars)
    plan.timing = timing
    if let loop {
      guard let source = songs[loop.id] else { throw PlayerIssue("Missing loop source.") }
      plan.overlap.loop = try LoopLayer.prepare(try LoopRequest(loop.fields),song:source,plan:plan)
    }
    let take = TransitionTake(from:from,to:to,analysed:true,mix:plan)
    guard take.fits(a,b,enabled:true) else { throw PlayerIssue("This pair conflicts with current timing directions.") }
    return take
  }
}

struct Repertoire {
  struct Entry: Codable {
    var id = UUID()
    var saved = Date()
    let name: String
    var notes, feedback, adapt: String
    var draft: PassageDraft?
    var pair: SavedHandover?
    var cuts: [RadioSampleBank.Cut]
    var groove: [SamplePattern.Hit]?
    var bpm: Double?
    var files: [String:RadioAnalysisCache.FileVersion]
    var credits: [String:String]
    var grooveBeats: Double?
    var grooveBand: GrooveBand?
    var grooveDetected: Int?
    var stemSources: [String:String]?

    // Older groove entries stored the cut and BPM, without an explicit span.
    var storedGroove: GrooveMeasurement? {
      guard let groove, !groove.isEmpty, groove.count <= 64 else { return nil }
      let legacy = cuts.first.flatMap { cut in bpm.map { cut.seconds*$0/60 } }
      guard let span = grooveBeats ?? legacy, span.isFinite, span > 0 else { return nil }
      return GrooveMeasurement(span:span,band:grooveBand ?? .full,hits:groove,detected:grooveDetected ?? groove.count)
    }
    var summary: Object {
      var row: Object = ["item":id.uuidString,"name":name,"tracks":credits,"keys":cuts.map(\.key),
                         "type":draft != nil ? "passage" : pair != nil ? "pair" : groove != nil ? "groove" : "sample"]
      if !notes.isEmpty { row["notes"] = notes }
      if !feedback.isEmpty { row["feedback"] = feedback }
      if !adapt.isEmpty { row["adapt"] = adapt }
      row["bpm"] = bpm
      row["beats"] = draft?.length ?? pair?.beats
      if let rhythm = storedGroove {
        row["beats"] = rhythm.span
        row["band"] = rhythm.band.rawValue
        row["hit_count"] = rhythm.hits.count
        row["groove_only"] = cuts.isEmpty
      }
      return row
    }
  }

  let folder: URL
  init(folder: URL) { self.folder = folder }
  init(_ library: Catalog) throws {
    guard let db = library.memoryURL else { throw PlayerIssue("Open a persistent library first.") }
    folder = db.appendingPathExtension("repertoire")
  }
  private func url(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString+".plist") }
  private func dataURL(_ id: UUID, _ i: Int) -> URL { folder.appendingPathComponent("\(id.uuidString)-\(i).pcm") }

  func search(_ query: String, offset: Int) throws -> Object {
    let terms = librarySearchText(query).split(separator:" ").map(String.init)
    var matches = [Entry]()
    if FileManager.default.fileExists(atPath:folder.path) {
      for file in try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil) where file.pathExtension == "plist" {
        try Task.checkCancellation()
        guard let e = RadioAnalysisCache.read(Entry.self,from:file,maxBytes:2_000_000) else { continue }
        let text = librarySearchText([e.name,e.notes,e.feedback,e.adapt,e.credits.values.joined(separator:" ")].joined(separator:" "))
        if terms.allSatisfy({ text.contains($0) }) { matches.append(e) }
      }
    }
    let start = min(matches.count,max(0,offset))
    let page = matches.sorted { $0.saved > $1.saved }.dropFirst(start).prefix(10)
    var row: Object = ["count":matches.count,"items":page.map(\.summary)]
    if start+page.count < matches.count { row["next_offset"] = start+page.count }
    return row
  }
  func read(_ key: String?) throws -> Entry {
    guard let key, let id = UUID(uuidString:key),
          let entry = RadioAnalysisCache.read(Entry.self,from:url(id),maxBytes:2_000_000), entry.id == id else {
      throw PlayerIssue("Use an item ID returned by repertoire search.")
    }
    return entry
  }
  func store(_ entry: Entry, new: [String:RadioSample]? = nil) throws {
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    var created = [URL]()
    do {
      if let new {
        for (i,cut) in entry.cuts.enumerated() where cut.masterIDs != nil {
          guard let sample = new[cut.key], sample.cut == cut else { throw PlayerIssue("That master cut has expired.") }
          let path = dataURL(entry.id,i)
          try sample.frames.withUnsafeBytes { try Data($0).write(to:path,options:.withoutOverwriting) }
          created.append(path)
        }
      }
      try Task.checkCancellation()
      try PropertyListEncoder().encode(entry).write(to:url(entry.id),options:.atomic)
    } catch {
      for path in created { try? FileManager.default.removeItem(at:path) }
      throw error
    }
  }

  func restore(_ entry: Entry, songs: [String:Song], only: Set<String>? = nil, retain: Set<String> = []) throws -> [String:RadioSample] {
    let needed = retain.union(entry.cuts.filter { only?.contains($0.key) != false }.flatMap(\.trackIDs))
    for (id,version) in entry.files where only == nil || needed.contains(id) {
      guard let song = songs[id], let current = RadioAnalysisCache.FileVersion(song.url),
            version.matchesAtSamePath(current) else { throw PlayerIssue("An original recording changed or is missing. Check the saved version.") }
    }
    var pads = [String:RadioSample]()
    for (i,cut) in entry.cuts.enumerated() where only?.contains(cut.key) != false {
      if cut.isInstrument {
        pads[cut.key] = try RadioSample.instrument(cut,songs:songs)
        continue
      }
      guard let song = songs[cut.id] else { throw PlayerIssue("Sample source missing.") }
      guard (0.02...8).contains(cut.seconds), cut.start_seconds.isFinite, cut.start_seconds >= 0 else {
        throw PlayerIssue("Invalid saved sample interval.")
      }
      if cut.masterIDs == nil {
        guard !song.mixIntent.protected.contains(where:{ $0.overlaps(cut.start_seconds..<(cut.start_seconds+cut.seconds)) }) else {
          throw PlayerIssue("A saved sample now overlaps a protected section.")
        }
        pads[cut.key] = try RadioSample.read(song,name:cut.name,stem:cut.stem,start:cut.start_seconds,seconds:cut.seconds,saved:cut)
      } else {
        guard let file = try? FileHandle(forReadingFrom:dataURL(entry.id,i)) else {
          throw PlayerIssue("Missing master cut.")
        }
        defer { try? file.close() }
        let n = Int((cut.seconds*MixDeck.hz).rounded())
        var frames = [SIMD2<Float>](repeating:.zero,count:n)
        guard let bytes = try file.read(upToCount:n*8+1), bytes.count == n*8 else { throw PlayerIssue("Incomplete master cut.") }
        _ = frames.withUnsafeMutableBytes { bytes.copyBytes(to:$0) }
        guard frames.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { throw PlayerIssue("Invalid master samples.") }
        let peak = frames.reduce(Float.zero) { max($0,abs($1.x),abs($1.y)) }
        pads[cut.key] = RadioSample(cut:cut,frames:frames,peak:peak,duration:cut.seconds)
      }
    }
    return pads
  }
}

extension PassageStudio {
  func repertoire(_ args: Object, library: Catalog, active: [String:Song], takes: [String:TransitionTake],
                  nextID: String, archive: Repertoire? = nil) async throws -> (Object,TransitionTake?) {
    let repo = try archive ?? Repertoire(library)
    func text(_ k: String) -> String { String((args[k] as? String ?? "").prefix(600)).trimmingCharacters(in:.whitespacesAndNewlines) }
    switch args["action"] as? String ?? "search" {
    case "search":
      return (try await Self.prepare { try repo.search(text("query"),offset:args["offset"] as? Int ?? 0) },nil)
    case "save":
      let name = text("name")
      guard (1...64).contains(name.count), ["passage","audition_id","key"].filter({args[$0] != nil}).count == 1 else {
        throw PlayerIssue("Give a name and one passage, audition_id or sample key.")
      }
      let timingOnly = args["groove_only"] as? Bool ?? false
      let band = GrooveBand(rawValue:args["band"] as? String ?? "full")
      guard args["groove_only"] == nil || args["groove_only"] is Bool,
            let band, args["band"] == nil || args["band"] is String,
            !timingOnly && args["band"] == nil || args["key"] is String else {
        throw PlayerIssue("Use groove_only or band with a pad key. Choose full, low or high.")
      }
      let score = drafts[text("passage")] ?? bank.recent.playedScore(text("passage"))
      let pair = takes[text("audition_id")].map(SavedHandover.init)
      var samples = [String:RadioSample]()
      var ids = Set<String>()
      if let score {
        for clip in score.clips {
          if let sample = clip.sample { samples[sample.cut.key] = sample }
          else { ids.insert(clip.song.id) }
        }
      } else if let pair { ids.formUnion(pair.ids) }
      else {
        guard args["key"] != nil else { throw PlayerIssue("Choose an available passage or audition ID.") }
        let sample = try await pad(text("key"),library:library,active:active)
        samples[sample.cut.key] = sample
      }
      for sample in samples.values { ids.formUnion(sample.cut.trackIDs) }
      let tempo = (args["bpm"] as? NSNumber)?.doubleValue
      let entry = try await Self.prepare {
        var rhythm: GrooveMeasurement?
        if let sample = samples[text("key")], timingOnly || tempo != nil || args["band"] != nil {
          rhythm = try sample.measureGroove(bpm:tempo,band:band)
          guard rhythm?.hits.isEmpty == false else {
            throw PlayerIssue("No attacks to save. Try another band or cut.")
          }
        }
        if timingOnly {
          guard let rhythm, let sample = samples[text("key")] else {
            throw PlayerIssue("Use a sample key to save a groove.")
          }
          // Save beat times and velocities only. The recipe is usable
          // after a temporary master recording or source pad expires.
          let entry = Repertoire.Entry(name:name,notes:text("notes"),feedback:text("feedback"),adapt:text("adapt"),
            cuts:[],groove:rhythm.hits,bpm:rhythm.span*60/sample.cut.seconds,files:[:],credits:[:],
            grooveBeats:rhythm.span,grooveBand:rhythm.band,grooveDetected:rhythm.detected)
          try Task.checkCancellation()
          try repo.store(entry)
          return entry
        }
        var versions = [String:RadioAnalysisCache.FileVersion](), credits = [String:String]()
        for id in ids {
          guard let song = active[id] ?? library.byID[id], let version = RadioAnalysisCache.FileVersion(song.url) else {
            throw PlayerIssue("Original recording missing.")
          }
          versions[id] = version
          credits[id] = song.artist+" "+song.title
        }
        var entry = Repertoire.Entry(name:name,notes:text("notes"),feedback:text("feedback"),adapt:text("adapt"),
          draft:score?.draft,pair:pair,cuts:samples.values.map(\.cut),groove:rhythm?.hits,bpm:tempo ?? score?.bpm,
          files:versions,credits:credits,grooveBeats:rhythm?.span,grooveBand:rhythm?.band,grooveDetected:rhythm?.detected)
        for (id,_) in entry.stemReferences {
          if let song = active[id] ?? library.byID[id] {
            if entry.stemSources == nil { entry.stemSources = [:] }
            entry.stemSources?[id] = try StemSet.directory(song.url).lastPathComponent
          }
        }
        try repo.store(entry,new:samples)
        return entry
      }
      return (entry.summary,nil)
    case "inspect":
      let item = try repo.read(text("item"))
      var row = item.summary
      if let draft = item.draft { row["draft"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(draft)) }
      return (row,nil)
    case "annotate":
      var entry = try repo.read(text("item"))
      guard ["notes","feedback","adapt"].contains(where:{args[$0] != nil}) else { throw PlayerIssue("Supply notes, feedback or adapt.") }
      if args["notes"] != nil { entry.notes = text("notes") }
      if args["feedback"] != nil { entry.feedback = text("feedback") }
      if args["adapt"] != nil { entry.adapt = text("adapt") }
      try repo.store(entry)
      return (entry.summary,nil)
    case "recall":
      let entry = try repo.read(text("item"))
      var songs = [String:Song]()
      let required = Set(entry.files.keys).union(entry.cuts.flatMap(\.trackIDs))
      for id in required { songs[id] = active[id] ?? library.byID[id] }
      let key = "recall-"+UUID().uuidString.prefix(10)
      let since = ContinuousClock.now
      let prepared = try await Self.prepare { () -> ([String:RadioSample],DeckPassage?,TransitionTake?) in
        let leads = entry.draft?.parts.filter { $0.lead_beat != nil }.map(\.id) ?? []
        guard leads.allSatisfy({ library.material[$0] == nil }),
              [entry.pair?.from,entry.pair?.to].compactMap({$0}).allSatisfy({library.material[$0] == nil}) else {
          throw PlayerIssue("A saved lead is now classified as layer material.")
        }
        let restored = try repo.restore(entry,songs:songs)
        let score = try entry.draft.map { try DeckPassage.resolve(String(key),$0,songs:songs,samples:restored) }
        return (restored,score,try entry.pair?.restore(songs))
      }
      try Task.checkCancellation()
      sources.formUnion(songs.keys)
      for (key,sample) in prepared.0 {
        pads[key] = sample
        if sample.cut.masterIDs == nil { _ = bank.store(sample.cut) } else { bank.storeMaster(sample) }
      }
      var row = entry.summary
      if let groove = entry.groove { row["hits"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(groove)) }
      if var score = prepared.1 {
        if jobs != nil { score.watchStems(since:since) }
        drafts[score.name] = score
        row["draft"] = score.metadata
      }
      if let take = prepared.2 {
        row["audition_id"] = nextID
        row["exit_seconds"] = take.mix.exit
        row["entry_seconds"] = take.mix.entry
        row["order"] = [take.from,take.to]
      }
      return (row,prepared.2)
    default: throw PlayerIssue("Use search, save, annotate or recall.")
    }
  }
}
