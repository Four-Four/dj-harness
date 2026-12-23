import AVFoundation
import Foundation

extension Diagnostics {
  // Run explicitly on the Mac. This uses the same library, persistent store, reader,
  // graph and query path as the app. No network requests, speaker output or model calls.
  static func connectionsPilot() async throws {
    let defaults = UserDefaults.standard
    func url(_ key: String) -> URL? {
      defaults.string(forKey: key).map { URL(fileURLWithPath: $0) }
    }
    let clock = ContinuousClock()
    let opening = clock.now
    var library: Catalog
    if defaults.bool(forKey: "folderMode"), let root = url("musicFolder") {
      library = try await LibraryReader.folder(root)
    } else if let db = url("database") ?? LibraryReader.defaultDatabase {
      library = try LibraryReader.rekordbox(db, cloud: url("cloudFolder"))
    } else { throw PlayerIssue("Choose a library in Settings first.") }
    library.sound = try LibrarySoundIndex.load(library.songs, cache: library.analysisCache)
    library.graph = try ConnectionAnalysis.load(library)
    let before = library.graph.measuredIDs.count
    print("Indexed \(library.graph.count) tracks, \(before) with comparable sound in \(opening.duration(to: clock.now)).")
    let start = clock.now
    let progress = try await ConnectionAnalysis.run(library, director: nil, limit: max(0, 500 - before)) { update in
      if update.processed.isMultiple(of: 80) { print("Audio scan \(update.status)") }
    }
    let scanned = clock.now
    library.graph = try ConnectionAnalysis.load(library)
    print("Audio scan \(progress.status) in \(start.duration(to: scanned)), \(library.graph.sampled) with excerpts. Reload \(scanned.duration(to: clock.now)).")
    let measured = library.graph.measuredIDs
    let seeds = library.songs.filter { measured.contains($0.id) }.sorted { $0.id < $1.id }.prefix(64)
    try require(!seeds.isEmpty, "pilot needs readable local audio")
    var connected = 0, crossGenre = 0, outsideTempo = 0, audio = 0
    var examples = [String]()
    let querying = clock.now
    for song in seeds {
      let options = library.graph.connections(from: song.id, in: library, excluding: [],
        filters: ["limit": 8])
      try require(!options.contains { $0.id == song.id } && Set(options.map(\.id)).count == options.count,
                  "connections are distinct and exclude seed")
      if !options.isEmpty { connected += 1 }
      if options.contains(where: { $0.reasons.contains { $0.hasPrefix("Similar") } }) { audio += 1 }
      let difference = options.first {
        !$0.song.genre.isEmpty && !song.genre.isEmpty && $0.song.genre != song.genre
      }
      if difference != nil { crossGenre += 1 }
      let wide = options.first { candidate in
        guard let a = song.bpm, let b = candidate.song.bpm else { return false }
        return abs(a / b - 1) > 0.06
      }
      if wide != nil { outsideTempo += 1 }
      if examples.count < 5, let sample = wide ?? difference {
        examples.append("\(song.artist) — \(song.title) → \(sample.song.artist) — \(sample.song.title) · \(sample.reasons.joined(separator: ", "))")
      }
    }
    print("\(seeds.count) shortlists in \(querying.duration(to: clock.now)): \(connected) connected, \(audio) with audio links, \(crossGenre) across genres, \(outsideTempo) beyond 6% tempo.")
    for line in examples { print(line) }
    var lengths = [Int]()
    for seed in seeds.prefix(12) {
      let path = library.graph.continuation(from: seed.id, in: library, route: .explore,
        history: [], excluded: [], count: 12)
      try require(Set(path.map(\.id) + [seed.id]).count == path.count + 1,
        "local station respects history and pending choices")
      lengths.append(path.count)
    }
    print("Unique successors returned per local route (12 requested): \(lengths)")
  }

  static func checkConnections(_ first: Song, _ second: Song, root: URL) async throws {
    var a = first
    var b = second
    a.artist = "A"
    a.label = "South"
    b.artist = "B"
    b.genre = "Ambient"
    b.bpm = 76
    var library = Catalog([a, b], memoryURL: root.appendingPathComponent("connections.sqlite"))
    library.graph = try ConnectionAnalysis.load(library)
    let initial = try await ConnectionAnalysis.run(library, director: nil, limit: 10) { _ in }
    library.graph = try ConnectionAnalysis.load(library)
    let warm = try await ConnectionAnalysis.run(library, director: nil, limit: 10) { _ in }
    try require(initial.processed == 2 && library.graph.sampled == 2 && warm.total == 0,
      "sample real PCM once and reload the persistent graph")
    let original = library.graph.profiles[a.id]
    try require(original?.excerpts?.count == 3, "three sections for a full-length track")
    var director = Director(provider: .openAI, model: "fixture", key: "fixture", web: false)
    var calls = 0
    director.transport = { request in
      calls += 1
      let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! Object
      let input = (body["input"] as! [Object])[0]["content"] as! String
      try require(!input.contains(root.path) && input.contains("excerpts"), "local files stay local")
      let rows: [Object] = [
        ["id": a.id, "character": "Percussive", "tags": ["angular"], "next": ["misty"], "basis": "inferred"],
        ["id": b.id, "character": "Dissolve", "tags": ["misty"], "next": [], "basis": "recording"],
      ]
      let content: Object = ["type": "output_text", "text": try Director.json(rows)]
      let reply: Object = ["output": [["type": "message", "content": [content]] as Object]]
      return (try JSONSerialization.data(withJSONObject: reply),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    _ = try await ConnectionAnalysis.run(library, director: director, limit: 10) { _ in }
    library.graph = try ConnectionAnalysis.load(library)
    _ = try await ConnectionAnalysis.run(library, director: director, limit: 10) { _ in }
    try require(calls == 1 && library.graph.sampled == 2 && library.graph.interpreted == 2,
      "one bounded model batch leaves measurements intact and is not repeated")
    func options(_ seed: Song, _ excluded: Set<String> = [], _ args: Object = [:]) -> [MusicGraph.Match] {
      library.graph.connections(from: seed.id, in: library, excluding: excluded, route: .related, filters: args)
    }
    try require(options(a).map(\.id) == [b.id] && options(b).isEmpty,
      "director links are directional and survive a genre and tempo change")
    try require(options(a, [b.id]).isEmpty && options(a, [], ["year_min": 2024]).isEmpty &&
      library.search(["query": "misty"], excluding: []).map(\.id) == [b.id],
      "respect exclusions and filters and search descriptions")
    calls = 0
    director.transport = { request in
      calls += 1
      let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! Object
      let input = body["input"] as! [Object]
      if calls == 1 {
        try require((input.first?["content"] as? String)?.contains("connected_tracks") == true,
          "director gets musical suggestions automatically")
      } else {
        try require((input.last?["output"] as? String)?.contains("misty") == true, "director can follow graph links")
      }
      let choose = calls == 2
      let args: Object = choose
        ? ["ids": [b.id], "reason": "A contrast", "notebook": "", "handovers": [["id": b.id, "style": "fade"]]]
        : ["seed_id": a.id, "route": "detour"]
      let item: Object = ["type": "function_call", "call_id": "graph\(calls)",
        "name": choose ? "choose_tracks" : "explore_connections", "arguments": try Director.json(args)]
      return (try JSONSerialization.data(withJSONObject: ["output": [item]]),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let selection = try await director.select(catalog: library, instructions: ["Change direction"],
      notes: "", history: [], current: a, excluded: [a.id])
    let next = selection.songs(in: library).first
    try require(next?.id == b.id && next?.handover == .fade, "selection retains explicit handover")
    let memory = try MusicMemory(library.memoryURL!)
    var note: Object = ["key": "reverse", "text": "Try the reverse direction for contrast",
      "tags": ["play-next"], "track_ids": [b.id, a.id], "source": "listener"]
    _ = try memory.save(note, known: [a.id, b.id])
    library.graph = try ConnectionAnalysis.load(library)
    try require(options(b).map(\.id) == [a.id], "a saved play-next note adds the reverse edge")
    note["tags"] = ["mix issue"]
    _ = try memory.save(note, known: [a.id, b.id])
    library.graph.apply(try memory.connectionNotes())
    try require(options(b).isEmpty && options(a).count == 1, "technical notes cannot penalize the pairing")
    let local = library.graph.continuation(from: a.id, in: library, route: .detour,
      history: [], excluded: [], count: 3)
    try require(local.map(\.id) == [b.id] && local.first?.handover == .fade,
      "a difficult local pairing changes handover and keeps the record")
    for style in [RadioHandover.fade, .cut] {
      let bus = MixBus()
      b.handover = style
      let out = try MixDeck(a), inc = try MixDeck(b)
      bus.current = out
      bus.queued = inc
      try bus.begin(prompt: true)
      let buffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: MixDeck.hz, channels: 2)!,
        frameCapacity: 256)!
      var reported = false
      for _ in 0..<320 where bus.current === out {
        let played = try bus.render(into: buffer)
        if bus.current === out {
          try require(inc.position == 0 && played == nil, "incoming clock and history wait until fade-out ends")
        } else { reported = played === inc }
      }
      try require(bus.current === inc && reported && inc.position < 0.006 && inc.speed == 1,
        "clean switch from the start at natural speed")
    }
    var unknown = a
    unknown.title = "Different mix"
    let edited = Catalog([unknown], memoryURL: library.memoryURL)
    let refreshed = try ConnectionAnalysis.load(edited)
    try require(refreshed.interpreted == 0 && refreshed.sampled == 1,
      "edited recording credits invalidate model knowledge only")
    print("Connections: local sample cache, model batch, directed discovery and fade/cut PCM passed.")
  }
}
