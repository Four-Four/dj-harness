import RadioDatabase
import AVFoundation
import Foundation
import RadioBackend

enum Diagnostics {
  static func require(_ condition: Bool, _ label: String) throws {
    if !condition { throw PlayerIssue("Check failed: " + label) }
  }
  static func run() -> Never {
    Task.detached {
      do {
        if CommandLine.arguments.contains("--connections-pilot") {
          try await connectionsPilot()
        } else if CommandLine.arguments.contains("--library-check") {
          guard let db = LibraryReader.defaultDatabase else {
            throw PlayerIssue("No default rekordbox database.")
          }
          let cloud = UserDefaults.standard.string(forKey: "cloudFolder").map {
            URL(fileURLWithPath: $0)
          }
          let clock = ContinuousClock()
          let opening = clock.now
          var library = try LibraryReader.rekordbox(db, cloud: cloud)
          let metadataReady = clock.now
          print(
            "Rekordbox: \(library.songs.count) readable audio paths, \(library.unavailable) unavailable."
          )
          // Exercise a genuinely empty cache without changing the player's own cache.
          let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
          let cache = RadioAnalysisCache(directory: scratch)
          defer { try? FileManager.default.removeItem(at: scratch) }
          let start = clock.now
          let cold = try LibrarySoundIndex.load(library.songs, cache: cache)
          let firstPass = clock.now
          library.sound = try LibrarySoundIndex.load(library.songs, cache: cache)
          let indexed = clock.now
          try require(
            library.sound.byID == cold.byID, "warm cache returns the same sound measurements")
          print(
            "Metadata ready in \(opening.duration(to: metadataReady)); cold measurement index \(start.duration(to: firstPass)); warm measurement index \(firstPass.duration(to: indexed))."
          )
          let page = library.rankedPage(
            ["year_min": 2020, "sound": ["energy": 0.25, "vocal_fraction": 0.0]], excluding: [])
          let elapsed = indexed.duration(to: clock.now)
          print(
            "4/4 measurements: \(library.sound.counts)."
          )
          print(
            "Search since 2020: \(page.total) eligible tracks, \(page.rows.count) on first page in \(elapsed)."
          )
        } else if let index = CommandLine.arguments.firstIndex(of: "--folder-check"),
          index + 1 < CommandLine.arguments.count
        {
          let c = try await LibraryReader.folder(
            URL(fileURLWithPath: CommandLine.arguments[index + 1]))
          try require(c.songs.count >= 2, "folder import needs two readable tracks")
          let out = try MixDeck(c.songs[0])
          let inc = try MixDeck(c.songs[1])
          for song in [out.song, inc.song] {
            let details = try TrackInspection.details(song)
            try require(
              details["four_four_audio"] != nil || details["sampled_audio"] != nil,
              "analysis available for real file")
          }
          try out.seek(max(0, out.duration - 12))
          let bus = MixBus()
          bus.current = out
          bus.queued = inc
          try bus.begin()
          let mode = bus.snapshot.mix
          let pcm = AVAudioPCMBuffer(
            pcmFormat: AVAudioFormat(standardFormatWithSampleRate: MixDeck.hz, channels: 2)!,
            frameCapacity: 4096)!
          var peak: Float = 0
          for _ in 0..<200 where bus.current === out {
            try bus.render(into: pcm)
            for i in 0..<Int(pcm.frameLength) { peak = max(peak, abs(pcm.floatChannelData![0][i])) }
          }
          try require(peak > 0.001 && bus.current === inc, "real-file PCM handoff")
          print(
            "PASS: imported \(c.songs.count) tracks, decoded both sources and rendered a \(mode.lowercased()) through handoff. Peak \(peak)."
          )
        } else {
          try await exercise()
          print(
            "PASS: persistent music memory, catalog discovery, bass handovers, account sign-in, model-directed blends, selection limits, all four provider/access combinations, track inspection, grid and pulse detection, playback BPM, paused seek, seek across a buffered handover, pitch lock and PCM handoff."
          )
        }
        exit(0)
      } catch {
        FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
        exit(1)
      }
    }
    dispatchMain()
  }
  private static func exercise() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let cue = PlayedSet.Cue(frame:0, deck:1, title:"First record", artist:"Test", source:0)
    try SetNotebookPDF.write(SetNotes(PlayedSet(frames:48000, cues:[cue])), to:root.appendingPathComponent("test.pdf"))
    try await checkAccountAccess(in: root)
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    func fixture(_ name: String, _ bpm: Double, _ shift: Double, _ year: Int) throws -> Song {
      let url = root.appendingPathComponent(name + ".caf")
      var settings = format.settings
      settings[AVLinearPCMIsNonInterleaved] = false
      let file = try AVAudioFile(forWriting: url, settings: settings)
      let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000)!
      b.frameLength = 48000
      for s in 0..<20 {
        for i in 0..<48000 {
          let t = Double(s) + Double(i) / 48000 - shift
          let phase = t.truncatingRemainder(dividingBy: 60 / bpm)
          let v: Float =
            t >= 0 && phase < 0.08 ? Float(0.6 * sin(phase * 440) * exp(-phase * 32)) : 0
          b.floatChannelData![0][i] = v
          b.floatChannelData![1][i] = v
        }
        try file.write(from: b)
      }
      var data = Data("PMAI".utf8)
      func put(_ n: Int, _ width: Int) {
        for i in (0..<width).reversed() { data.append(UInt8(truncatingIfNeeded: n >> (8 * i))) }
      }
      let n = Int((20 - shift) * bpm / 60)
      put(28, 4)
      put(52 + n * 8, 4)
      put(0, 4)
      put(0, 4)
      put(0, 4)
      put(0, 4)
      data.append(contentsOf: "PQTZ".utf8)
      put(24, 4)
      put(24 + n * 8, 4)
      put(0, 4)
      put(0, 4)
      put(n, 4)
      for i in 0..<n {
        put(i % 4 + 1, 2)
        put(Int(bpm * 100), 2)
        put(Int((shift + Double(i) * 60 / bpm) * 1000), 4)
      }
      let anlz = root.appendingPathComponent(name + ".DAT")
      try data.write(to: anlz)
      return Song(
        id: name, title: name, genre: "Techno", bpm: bpm, year: year, duration: 20, url: url,
        analysis: anlz)
    }
    let a = try fixture("First", 120, 0.12, 2018)
    try checkMixPoints(in: root)
    try await checkSeparation(a, in: root)
    var b = try fixture("Second", 124, 0.32, 2022)
    b.myTags = ["Late night"]
    b.remixer = "Nightshift"
    try await checkConnections(a, b, root: root)
    try checkAnalysisCache(a, b, root: root)
    try await checkMusicMemory(a, b, root: root)
    try checkBassHandover(grid: a.analysis, root: root)
    try checkLibraryDiscovery(a, b, root: root)
    let cat = Catalog([a, b])
    try require(cat.search(["year_min": 2020], excluding: []).map(\.id) == [b.id], "date filter")
    try require(
      cat.search(["tag": "night", "query": "nightshift"], excluding: []).map(\.id) == [b.id],
      "search tags and remixer")
    let cached: Object = [
      "version": 3,
      "record": [
        "phraseGridVersion": 9, "phrases": ["sections": [["kind": "intro", "start": 0.0]]],
        "intelligence": [
          "version": 12, "bassWeight": 0.4, "vocalRegions": [["start": 1.0, "end": 4.0]],
        ],
      ],
    ]
    let recordURL = TrackInspection.recordURL(b.url, in: root)!
    try JSONSerialization.data(withJSONObject: cached).write(to: recordURL)
    let detail = try TrackInspection.details(b, records: root)
    try require(
      (detail["four_four_vocals"] as? Object)?["fraction_of_track"] as? Double == 0.15
        && detail["four_four_arrangement"] != nil && detail["sampled_audio"] == nil,
      "4/4 analysis and voice regions")
    let stemOnly: Object = [
      "version": 3,
      "record": [
        "stemVocalEvidence": [
          "version": 1,
          "duration": 20, "regions": [] as [Object],
        ]
      ],
    ]
    try JSONSerialization.data(withJSONObject: stemOnly).write(to: recordURL)
    let partial = try TrackInspection.details(b, records: root)
    try require(
      (partial["four_four_vocals"] as? Object)?["fraction_of_track"] as? Double == 0
        && partial["sampled_audio"] != nil,
      "preserve measured absence of vocals even for a partial record")
    try JSONSerialization.data(withJSONObject: ["version": 999]).write(to: recordURL)
    let fallback = try TrackInspection.details(b, records: root)
    try require(
      (fallback["sampled_audio"] as? [Object])?.count == 3 && fallback["four_four_audio"] == nil,
      "unknown cache version uses local excerpts")
    for provider in Provider.allCases {
      let selected = provider.presets[0]
      var pages = 0
      let listed = try await provider.availableModels(key: "test-only") { request in
        try require(request.url?.path == "/v1/models", "model list endpoint")
        try require(
          request.value(forHTTPHeaderField: provider == .openAI ? "Authorization" : "x-api-key")
            != nil, "model list credentials")
        if pages == 1 {
          try require(
            request.url?.query?.contains("after_id=first") == true, "model pagination cursor")
        }
        pages += 1
        let page: Object = [
          "data": [["id": pages == 1 ? "first" : "second"]], "last_id": "first",
          "has_more": provider == .anthropic && pages == 1,
        ]
        return (
          try JSONSerialization.data(withJSONObject: page),
          HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
      }
      try require(listed.count == (provider == .openAI ? 1 : 2), "account model discovery")
      for mode in DirectorAccess.allCases {
        var step = 0
        var d = Director(
          provider: provider, model: selected, key: mode == .apiKey ? "test-key" : "", web: true,
          access: mode)
        d.accountToken = { "test-grant" }
        d.transport = { request in
          let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! Object
          let input = try Director.json(body)
          let bearer = request.value(forHTTPHeaderField: "Authorization")
          let apiKey = request.value(forHTTPHeaderField: "x-api-key")
          if mode == .account {
            try require(bearer == "Bearer test-grant" && apiKey == nil, "account billing route")
          } else if provider == .anthropic {
            try require(apiKey == "test-key" && bearer == nil, "Anthropic API key route")
          } else {
            try require(bearer == "Bearer test-key", "OpenAI API key route")
          }
          if provider == .openAI {
            let ns = (body["tools"] as? [Object])?.first?["type"] as? String
            try require(
              body["store"] as? Bool == false
                && ((body["stream"] as? Bool == true) == (mode == .account))
                && ((ns == "namespace") == (mode == .account)), "OpenAI plan transport")
          }
          try require(!input.contains(root.path), "paths stay local")
          try require(
            request.url == provider.endpoint && body["model"] as? String == selected
              && (body["tools"] as? [Object])?.contains(where: { ($0["name"] ?? $0["type"]) as? String == "web_search" }) == true,
            "provider routing and web tool availability")
          if step == 3 {
            try require(input.contains("Select up to 4 distinct eligible IDs from your results."),
                        "invented id rejected with the non-DJ selection limit")
            try require(input.contains("Second"), "tool results sent back")
          }
          let name: String
          let args: Object
          switch step {
          case 0:
            try require(
              input.contains("browse_library") && input.contains("metadata_vocabulary"),
              "discovery available on the first turn")
            name = "browse_library"
            args = ["field": "tag", "year_min": 2020]
          case 1:
            try require(
              input.contains("Late night") && input.contains("distinct_values"),
              "scoped vocabulary reaches the provider")
            name = "search_library"
            args = ["tag": ["Late night", "Focus"], "year_min": 2020]
          case 3:
            name = "inspect_tracks"
            args = ["ids": ["made-up"]]
          case 4:
            try require(
              input.contains("Use one to four distinct ids"), "inspection rejects unknown ids")
            name = "inspect_tracks"
            args = ["ids": ["First", "Second"]]
          default:
            if step == 5 {
              try require(
                input.contains("sampled_audio") && input.contains("rms_dbfs")
                  && input.contains("Nightshift"), "measured evidence reaches provider")
            }
            name = "choose_tracks"
            args = [
              "ids": [step == 2 ? "made-up" : "Second"], "reason": "A fit", "notebook": "Study set",
              "timing": "now",
            ]
          }
          var item: Object =
            provider == .openAI
            ? [
              "type": "function_call", "call_id": "c\(step)", "name": name,
              "arguments": try Director.json(args),
            ] : ["type": "tool_use", "id": "c\(step)", "name": name, "input": args]
          if provider == .openAI && mode == .account { item["namespace"] = "radio" }
          step += 1
          let reply = [provider == .openAI ? "output" : "content": [item]]
          return (
            try JSONSerialization.data(withJSONObject: reply),
            HTTPURLResponse(
              url: provider.endpoint, statusCode: 200, httpVersion: nil, headerFields: nil)!
          )
        }
        if mode == .account && provider == .openAI {
          d.streamTransport = d.transport
          d.transport = { _ in throw PlayerIssue("Unexpected non-streamed account request.") }
        } else {
          d.streamTransport = { _ in throw PlayerIssue("Unexpected plan request.") }
        }
        let pick = try await d.select(
          catalog: cat, instructions: ["Study music since 2020"], notes: "", history: [],
          current: a, excluded: [a.id])
        try require(
          pick.ids == ["Second"] && pick.notes == "Study set" && pick.timing == .now && step == 6,
          "tool loop and immediate blend")
      }
    }
    try await checkSelectionEnd(catalog: cat, current: a, next: b)
    try await checkQueuedRequest(a, b)
    try checkImmediateMix(a, b)
    let out = try MixDeck(a)
    let inc = try MixDeck(b)
    try require(out.beats.count > 30 && inc.beats.first?.downbeat == true, "grid parse")
    let detected = try BeatAnalysis.pulse(out.file, at: 0, hint: 120)
    try require(!detected.isEmpty && abs(detected[0].time - 0.12) < 0.06, "detected beat phase")
    try out.seek(7.90)
    let plan = Overlap.plan(from: out, to: inc)
    try require(
      plan.matched && abs(plan.delay - 0.22) < 0.002 && abs(plan.rate - 120.0 / 124) < 0.0001
        && abs(plan.entry - 0.32) < 0.001, "bar launch and rate")
    let bus = MixBus()
    bus.current = out
    bus.queued = inc
    try bus.begin()
    let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
    var chunk = 0
    var power = 0.0
    while bus.current?.song.id == a.id && chunk < 650 {
      let mixed = try bus.render(into: pcm)
      let endFrame = (chunk + 1) * Int(pcm.frameCapacity)
      let firstNonzeroGainFrame = Int((plan.delay * MixDeck.hz).rounded()) + 1
      try require((mixed === inc) == (endFrame > firstNonzeroGainFrame),
        "play history identifies the first buffer containing the incoming track")
      for j in 0..<Int(pcm.frameLength) { power += Double(abs(pcm.floatChannelData![0][j])) }
      chunk += 1
    }
    try require(power > 100 && bus.current?.song.id == b.id && bus.plan == nil, "audible handoff")
    try require(
      abs(inc.position - (plan.entry + plan.seconds * plan.rate)) < 0.03,
      "source-clock alignment after overlap")
    try require(
      abs((bus.snapshot.bpm ?? 0) - 124 * inc.speed) < 0.0001, "tempo reflects playback rate")
    let third = try MixDeck(a)
    bus.queued = third
    let displaced = try bus.seek(to: 3, on: out, rate: 1)
    try require(
      displaced === third && bus.current === out && bus.queued === inc
        && bus.snapshot.position == 3,
      "restore displayed track after render-ahead and retain successor order")
    try bus.begin()
    try bus.render(into: pcm)
    _ = try bus.seek(to: 0.10, on: out, rate: 1)
    try require(
      bus.plan == nil && bus.queued === inc && abs(bus.snapshot.position - 0.1) < 1e-8,
      "seek out of an active mix")
    try bus.render(into: pcm)
    let expected = try MixDeck(a)
    try expected.seek(0.10)
    for i in 0..<Int(pcm.frameLength) {
      let reference = try expected.sample()
      if i >= 192 {
        try require(
          abs(pcm.floatChannelData![0][i] - reference.0 * 0.7) < 1e-5,
          "PCM resumes at requested source position")
      }
    }
    _ = try bus.seek(to: out.duration + 5, on: out, rate: 1)
    try require(
      bus.snapshot.position <= out.duration && out.remaining < 0.0001, "seek at end of track")
    try await checkPausedSeek(a, next: b)
    try checkPitch(in: root)
  }

  private static func checkSeparation(_ a: Song, in root: URL) async throws {
    guard StemSeparationService.radioUsesDemucs else {
      try require(ProcessInfo.processInfo.environment["DJ_HARNESS_DEMUCS"] == nil,
                  "Check the selected Demucs runtime and model files.")
      print("SKIP: optional Demucs runtime is not configured.")
      return
    }
    let testStems = root.appendingPathComponent("stems")
    let stems = try await StemSeparationService.prepareRadio(a.url,testDirectory:testStems)
    try require(stems.count == 4, "all four stems were created")
    for (part,file) in stems {
      let source = try AVAudioFile(forReading:file)
      let expectedChannels: AVAudioChannelCount = !StemSeparationService.radioUsesDemucs && part == "vocals" ? 1 : 2
      try require(source.length == 960000 && source.processingFormat.sampleRate == 48000 &&
                  source.processingFormat.channelCount == expectedChannels, "sample aligned " + part)
    }
    print("PASS: \(StemSeparationService.radioUsesDemucs ? "Demucs" : "Basic") created four aligned stems.")
  }

  private static func checkPausedSeek(_ song: Song, next: Song) async throws {
    let output = Output()
    let (states, feed) = AsyncStream<OutputState>.makeStream()
    output.onChange = { feed.yield($0) }
    defer { feed.finish() }
    let first = UUID()
    let stale = UUID()
    let last = UUID()
    output.enqueue([song, next], replace: true)
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        var sent: UUID?
        for await state in states where state.head.song?.id == song.id {
          try require(!state.playing, "seeking preserves pause")
          if sent == nil {
            sent = first
            output.seek(to: 11, trackID: song.id, token: first)
          } else if sent == first && state.lastSeek == first {
            try require(
              state.head.position == 11 && state.upcoming.first?.id == next.id,
              "seek forward retains queue")
            sent = stale
            output.seek(to: 9, trackID: next.id, token: stale)
          } else if sent == stale && state.lastSeek == stale {
            try require(state.head.position == 11, "stale drag cannot move another track")
            sent = last
            output.seek(to: -1, trackID: song.id, token: last)
          } else if sent == last && state.lastSeek == last {
            try require(state.head.position == 0, "seek back to start")
            return
          }
        }
        throw CancellationError()
      }
      group.addTask {
        try await Task.sleep(for: .seconds(8))
        throw PlayerIssue("Timed out waiting for paused seek.")
      }
      defer { group.cancelAll() }
      try await group.next()
    }
  }

  private static func checkPitch(in directory: URL) throws {
    let url = directory.appendingPathComponent("pitch-and-beat.caf")
    let native = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
    do {
      var settings = native.settings
      settings[AVLinearPCMIsNonInterleaved] = false
      let file = try AVAudioFile(forWriting: url, settings: settings)
      let input = AVAudioPCMBuffer(pcmFormat: native, frameCapacity: 44100)!
      input.frameLength = input.frameCapacity
      for i in 0..<44100 {
        input.floatChannelData![0][i] = 0.3 * Float(sin(2 * .pi * 440 * Double(i) / 44100))
        input.floatChannelData![1][i] = i % 22050 < 660 ? 0.65 : 0
      }
      for _ in 0..<8 { try file.write(from: input) }
    }
    let deck = try MixDeck(Song(id: "tone", title: "tone", url: url))
    for rate in [0.94, 1.0, 1.06] {
      try deck.seek(0)
      deck.speed = rate
      var prior: Float = 0
      var crossings: [Int] = []
      var clicks: [Double] = []
      for i in 0..<192000 {
        let (tone, click) = try deck.sample()
        if i >= 4800 && tone > 0 && prior <= 0 { crossings.append(i) }
        prior = tone
        let t = Double(i) / MixDeck.hz
        if click > 0.32 && t - (clicks.last ?? -1) > 0.25 { clicks.append(t) }
      }
      guard let first = crossings.first, let last = crossings.last, last > first else {
        throw PlayerIssue("Missing tone.")
      }
      let frequency = MixDeck.hz * Double(crossings.count - 1) / Double(last - first)
      try require(abs(frequency - 440) < 0.8, "rendered pitch at \(rate)x was \(frequency) Hz")
      let expectedBeats = Int(floor(4 * 2 * rate - 0.001)) + 1
      try require(
        clicks.count == expectedBeats
          && clicks.enumerated().allSatisfy {
            abs($0.element - Double($0.offset) * 0.5 / rate) < 0.016
          }, "rendered click timing at \(rate)x: \(clicks)")
      let bpm = 60 * Double(clicks.count - 1) / (clicks.last! - clicks.first!)
      print(
        String(
          format:
            "Pitch lock at %.2fx: %.2f Hz, rendered pulse %.2f BPM (source 440 Hz, 120 BPM, 44.1 kHz).",
          rate, frequency, bpm))
    }
    // Exercise the actual return-to-native ramp through the program bus.
    let bus = MixBus()
    try deck.seek(0.2)
    deck.speed = 1.06
    bus.current = deck
    let buffer = AVAudioPCMBuffer(
      pcmFormat: AVAudioFormat(standardFormatWithSampleRate: MixDeck.hz, channels: 2)!,
      frameCapacity: 24000)!
    for _ in 0..<9 {
      try bus.render(into: buffer)
      let x = buffer.floatChannelData![0]
      let crossings = (1..<Int(buffer.frameLength)).filter { x[$0 - 1] <= 0 && x[$0] > 0 }.count
      try require(abs(crossings * 2 - 440) <= 4, "pitch during return to native tempo")
    }
    try require(deck.speed == 1, "ramp reaches native tempo")
  }
}
