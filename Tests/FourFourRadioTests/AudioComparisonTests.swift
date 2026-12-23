import AVFoundation
import Testing
@testable import FourFourRadio

struct AudioComparisonTests {
  @Test @MainActor func validateClipBytesAndKeepReportsSeparateFromRequests() async throws {
    func silence(_ bytes: Int) -> AudioComparison.Passage {
      let part: Object = ["type":"input_audio",
        "format":["type":"audio/pcm","sample_rate":24000] as Object,
        "audio_url":"data:audio/pcm;base64," + Data(count: bytes).base64EncodedString()]
      return .init(label:"Test mix", display:"Test mix · 1s", seconds:1, part:part)
    }
    #expect(throws: PlayerIssue.self) { try AudioComparison.Batch([silence(47_998)], turn: 2) }
    let batch = try AudioComparison.Batch([silence(48_000)], turn: 2)
    let key = "clip-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:key))
    defer { defaults.removePersistentDomain(forName:key) }
    let work = DJWorkLog(defaults)
    let sink = work.begin(.research, purpose:"Check audio") { _ in }
    sink(.init(1, "DJ", "audition_transition", "Requested track pair"))
    #expect(work.current?.clipReports == nil)
    await batch.log([], turn:2, to:sink)
    work.finish()
    let history = try #require(DJWorkLog(defaults).history.first)
    let report = try #require(history.clipReports?.first)
    #expect(report.contains("Silent audio") && report.contains("No listening report"))
    #expect(!report.contains("base64") && history.steps.count == 1)
  }

  private func track(_ folder: URL, rate: Double, channels: AVAudioChannelCount) throws -> Song {
    let url = folder.appendingPathComponent("private-file-\(Int(rate)).wav")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(rate)))
    var settings = format.settings
    settings[AVLinearPCMIsNonInterleaved] = false
    let file = try AVAudioFile(forWriting: url, settings: settings)
    buffer.frameLength = buffer.frameCapacity
    for second in 0..<40 {
      for channel in 0..<Int(channels) {
        let amplitude = Float(second < 10 ? 0.1 : second < 30 ? 0.3 : 0.5)
        for i in 0..<Int(rate) {
          buffer.floatChannelData![channel][i] = amplitude * Float(sin(Double(i) * 440 * 2 * .pi / rate))
        }
      }
      try file.write(from: buffer)
    }
    return Song(id: String(Int(rate)), title: "A record", duration: 40, url: url)
  }

  @Test func directorChoosesThePassageAndCannotExceedTheAllowance() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let song = try track(dir, rate: 44100, channels: 2)
    var lib = Catalog([song], memoryURL: dir.appendingPathComponent("music.sqlite"))
    lib.graph = try ConnectionAnalysis.load(lib)
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "test", web: false)
    var calls = 0
    director.transport = { request in
      calls += 1
      let data = try #require(request.httpBody)
      #expect(!String(decoding: data, as: UTF8.self).contains("private-file"))
      let body = try #require(try JSONSerialization.jsonObject(with: data) as? Object)
      let messages = try #require(body["input"] as? [Object])
      let audio = messages.flatMap { $0["content"] as? [Object] ?? [] }.filter { $0["type"] as? String == "input_audio" }
      let output: [Object]
      if calls == 1 {
        #expect(audio.isEmpty)
        output = [["type":"function_call","name":"list_tracks","call_id":"first","arguments":"{}"]]
      } else if calls == 2 {
        #expect(audio.isEmpty)
        output = try [("../../../private", 1), (song.id, 5), (song.id, 2)].enumerated().map { i, clip in
          ["type":"function_call","name":"listen","call_id":"clip\(i)",
           "arguments":try Director.json(["id":clip.0,"start_seconds":15.25,"seconds":clip.1] as Object)]
        }
      } else {
        try #require(audio.count == 1)
        let url = try #require(audio.first?["audio_url"] as? String)
        let pcm = try #require(Data(base64Encoded: String(url.dropFirst("data:audio/pcm;base64,".count))))
        #expect(pcm.count == 5 * 24_000 * 2)
        let peak = pcm.withUnsafeBytes { $0.bindMemory(to: Int16.self)[2000..<6000].max() ?? 0 }
        #expect(abs(Int(peak) - 9830) < 150)
        output = [["type":"message","content":[["type":"output_text","text":"Done"]]]]
      }
      let result: Object = ["output":output, "usage":["input_tokens":200,"output_tokens":20]]
      return (try JSONSerialization.data(withJSONObject: result),
              HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let result = try await LibraryExploration.run(lib, director: director, options: .init(audioSeconds: 6)) { _ in }
    #expect(result.usage.last?.audioSeconds == 5)
    #expect(result.exploration?.seconds == 5 && calls == 3)
  }

  @Test(arguments: [1_800, 3_600])
  func extendedAnalysisAllowanceSurvivesContextChangesAndStopsAtTheLimit(seconds: Int) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let song = try track(dir, rate: 24_000, channels: 1)
    let library = Catalog([song], memoryURL: dir.appendingPathComponent("music.sqlite"))
    let director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "fixture", web: false)
    let session = try LibraryExploration.Session(library, director: director,
      options: .init(replies: 100, audioSeconds: seconds))
    func allowance(_ handoff: String? = nil) throws -> Int? {
      let opening = try session.opening(replies: 100, handoff: handoff)
      let content = try #require(opening["content"] as? String)
      let info = try #require(try JSONSerialization.jsonObject(with: Data(content.utf8)) as? Object)
      return info["clip_seconds_available"] as? Int
    }
    #expect(try allowance() == seconds)
    _ = try session.perform("list_tracks", [:])
    let clip: Object = ["id": song.id, "start_seconds": 2.0, "seconds": 12]
    for consumed in stride(from: 0, to: seconds, by: 72) {
      try autoreleasepool {
        for _ in 0..<6 {
          let result = try session.perform("listen", clip)
          try #require(result["attached"] as? String == song.id)
        }
        #expect(try session.perform("listen", clip)["error"] != nil)
        let parts = session.takeClips().map(\.part)
        #expect(parts.filter { $0["type"] as? String == "input_audio" }.count == 6)
        if consumed == 0 {
          #expect(session.receivedClipIDs.isEmpty)
        } else {
          session.receivedReply()
          #expect(session.receivedClipIDs == [song.id])
        }
        #expect(session.activity.seconds == consumed + 72)
      }
      if consumed == 576 { #expect(try allowance("Continue") == seconds - 648) }
    }
    #expect(try session.perform("listen", clip)["seconds_left"] as? Int == 0)
    #expect(session.takeClips().isEmpty)
    #expect(session.activity.seconds == seconds && session.activity.clipAllowance == seconds)
    let totals = try #require(try session.coverage()["library"] as? [Int])
    #expect(totals.last == 1)
  }

  @Test func repeatedRequestsKeepNotesButSendOnlyNewAudio() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let song = try track(dir, rate: 24000, channels: 1)
    let lib = Catalog([song], memoryURL: dir.appendingPathComponent("radio.sqlite"))
    var director = Director(provider:.openAI, model:"gpt-6.3-astra", key:"test", web:false)
    // Reproduce the seven additions to the 28 completed requests in the
    // interrupted run. Substitute generated tones for every library clip.
    let additions = [8:50, 10:68, 12:62, 19:66, 20:69, 22:26, 27:60]
    var calls = 0, encoded = 0, largest = 0
    director.transport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let input = try #require(body["input"] as? [Object])
      let parts = input.flatMap { $0["content"] as? [Object] ?? [] }
      let audio = parts.compactMap { $0["audio_url"] as? String }
      let bytes = audio.reduce(0) { $0 + ($1.split(separator:",").last?.utf8.count ?? 0) }
      #expect(bytes == (additions[calls - 1] ?? 0) * 64_000)
      encoded += bytes
      largest = max(largest, bytes)
      if calls >= 10 {
        #expect(try Director.json(input).contains("Sparse hi-hats"))
        #expect(try Director.json(input).contains("Audio history"))
        #expect(try Director.json(input).contains("Soft tapping over the hats"))
      }
      func call(_ name: String, _ args: Object) throws -> Object {
        ["type":"function_call", "name":name, "call_id":UUID().uuidString, "arguments":try Director.json(args)]
      }
      var output = [Object]()
      if calls == 28 {
        output = [try call("save_handoff", ["analysis_handoff":"Finished listening.", "summary":"Complete."])]
      } else if var seconds = additions[calls] {
        while seconds > 0 {
          let n = min(seconds, 12)
          output.append(try call("listen", ["id":song.id, "start_seconds":Double(seconds % 25), "seconds":n]))
          seconds -= n
        }
      } else if calls == 9 {
        output = [try call("save_note", ["key":"Details", "text":"Sparse hi-hats", "track_ids":[song.id],
                                         "clip_reports":["c9_1":"Soft tapping over the hats"]])]
      } else { output = [try call("list_tracks", [:])] }
      let result: Object = ["output":output,"usage":["input_tokens":100,"output_tokens":50]]
      return (try JSONSerialization.data(withJSONObject:result),
        HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let progress = try await LibraryExploration.run(lib, director:director,
      options:.init(replies:100,audioSeconds:600)) { _ in }
    #expect(calls == 28 && encoded == 25_664_000 && largest == 4_416_000)
    #expect(progress.exploration?.seconds == 401 && progress.usage.last?.audioSeconds == 60)
    #expect(progress.usage.responses == 28)
    #expect(try MusicMemory(lib.memoryURL!).recall(query:"sparse").count == 1)
  }

  @Test func failedClipUploadIsNotReplayedOrRefunded() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let song = try track(dir, rate:24000, channels:1)
    let lib = Catalog([song], memoryURL:dir.appendingPathComponent("radio.sqlite"))
    var director = Director(provider:.openAI, model:"gpt-6.3-astra", key:"test", web:false)
    var calls = 0
    director.transport = { request in
      calls += 1
      let raw = String(decoding:request.httpBody!, as:UTF8.self)
      #expect(raw.contains("data:audio/pcm;base64,") == (calls == 3))
      var output = [Object]()
      switch calls {
      case 1: output = [["type":"function_call","name":"list_tracks","arguments":"{}","call_id":"list"]]
      case 2:
        output = try (0..<7).map { index in
          ["type":"function_call","name":"listen","call_id":"sample\(index)",
           "arguments":try Director.json(["id":song.id,"start_seconds":index,"seconds":12] as Object)]
        }
      case 3:
        #expect(raw.contains("This upload is full"))
        throw URLError(.networkConnectionLost)
      default:
        #expect(raw.contains("72s of requested clips are unavailable") && raw.contains("48s remain"))
        #expect(!raw.contains("Audio history"))
        output = [["type":"message", "content":[["type":"output_text","text":"Continue without audio."]]]]
      }
      let result: Object = ["output":output, "usage":["input_tokens":100, "output_tokens":50]]
      return (try JSONSerialization.data(withJSONObject:result),
        HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let result = try await LibraryExploration.run(lib, director:director,
      options:.init(replies:4, audioSeconds:120), waitToRetry:{ _ in }) { _ in }
    #expect(calls == 4 && result.exploration?.seconds == 72)
    #expect(result.usage.last?.audioSeconds == nil && result.exploration?.retries == 1)
  }

  @Test(arguments: [false, true]) @MainActor func playbackClipsAreSeparateBoundedAndNeverReachTheTranscript(chat: Bool) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let record = try track(dir, rate: 44100, channels: 1)
    for allowance in [0, 5] {
      var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "private-key", web: false)
      let log = DirectorLog()
      director.transcript = log.begin(model: director.model)
      var calls = 0
      director.transport = { request in
        calls += 1
        let data = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? Object)
        let tools = try #require(body["tools"] as? [Object])
        let prompt = try AstraPayload.developer(body)
        #expect(prompt.contains("request actual audio") == (allowance > 0))
        #expect(tools.contains { $0["name"] as? String == "listen" } == (allowance > 0))
        if allowance > 0 && calls > 1 {
          let allowed = try AstraPayload.allowed(body)
          #expect(!allowed.contains("listen") && !allowed.contains("audition_transition"))
          #expect(allowed.contains("choose_tracks") && allowed.contains("list_tracks"))
        } else { #expect(body["tool_choice"] == nil) }
        let inputs = try #require(body["input"] as? [Object])
        let audio = inputs.flatMap { $0["content"] as? [Object] ?? [] }.filter { $0["type"] as? String == "input_audio" }
        #expect(audio.count == (allowance > 0 && calls == 2 ? 1 : 0))
        let output: [Object]
        if calls == 1 {
          output = try [("missing", 1), (record.id, 5), (record.id, 1)].enumerated().map { i, clip in
            ["type":"function_call","name":"listen","call_id":"clip\(i)",
             "arguments":try Director.json(["id":clip.0,"start_seconds":15.25,"seconds":clip.1] as Object)]
          }
        } else if calls == 2 {
          output = [["type":"function_call", "name":"list_tracks", "call_id":"look", "arguments":"{}"]]
        } else {
          let prior = inputs.compactMap { $0["content"] as? String }.filter { $0.contains("Audio history") }
          #expect(prior.count == (allowance > 0 ? 1 : 0))
          if allowance > 0 { #expect(prior.first?.contains("15.25s") == true) }
          let choice: Object = ["ids":[record.id], "notebook":"Ambient", "reason":"Soft pads"]
          output = [["type":"function_call", "name":"choose_tracks","call_id":"pick",
                     "arguments":try Director.json(choice)]]
        }
        return (try JSONSerialization.data(withJSONObject: ["output": output]),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
      let url = dir.appendingPathComponent("turn-\(allowance).sqlite")
      _ = try await director.select(catalog: Catalog([record], memoryURL: chat ? url : nil), instructions: ["Start here"], notes: "",
        history: [], current: nil, excluded: [], queued: [record], clipSeconds: allowance,
        dj: chat ? DJTurn(messages: [], playing: true) : nil)
      if chat { #expect(try MusicMemory(url).descriptionTotals().responses == 3) }
      #expect(calls == 3)
      let transcript = log.entries.map { $0.summary + ($0.details ?? "") }.joined()
      #expect(!transcript.contains("private-key") && !transcript.contains("private-file"))
      #expect(!transcript.contains("base64") && !transcript.contains("input_audio"))
      #expect(transcript.contains("Audio attachment") == (allowance > 0))
      #expect(transcript.contains("No listening report") == (allowance > 0))
      #expect(transcript.contains("A record · 5s at 15.25s"))
    }
  }

  @Test @MainActor func chatGPTPlanOmitsClipsEvenWhenRequestedAndKeepsSavedPairs() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let songs = try [track(dir, rate: 44100, channels: 1), track(dir, rate: 48000, channels: 2)]
    var library = Catalog(songs, memoryURL: dir.appendingPathComponent("music.sqlite"))
    library.graph = try ConnectionAnalysis.load(library)
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "", web: false, access: .account)
    #expect(!director.canSendClips)
    let log = DirectorLog()
    director.transcript = log.begin(model: director.model)
    director.accountToken = { "test" }
    director.transport = { _ in throw PlayerIssue("Unexpected API billing") }
    var calls = 0
    director.streamTransport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let tools = (body["tools"] as? [Object] ?? []).flatMap { $0["tools"] as? [Object] ?? [$0] }
      #expect(!tools.contains { $0["name"] as? String == "listen" })
      let input = try Director.json(body["input"] ?? [])
      #expect(!input.contains("input_audio") && !input.contains("clip_seconds_available"))
      #expect(!(body["instructions"] as? String ?? "").contains("ask for music clips"))
      let output: [Object]
      switch calls {
      case 1:
        output = [["type":"function_call", "name":"radio.list_tracks", "call_id":"list", "arguments":"{}"]]
      case 2:
        let pair = ["from": songs[0].id, "to": songs[1].id, "reason":"A pivot"]
        let save: Object = ["type":"function_call","name":"radio.connect_tracks","call_id":"save",
                            "arguments":try Director.json(["pairs":[pair]])]
        // Even stale tool calls from a previous version cannot attach audio.
        output = [save] + (0..<6).map { i in
          ["type":"function_call", "name":"radio.listen", "call_id":"clip\(i)",
           "arguments":"{\"id\":\"44100\",\"start_seconds\":2,\"seconds\":5}"]
        }
      default:
        #expect(input.contains("Clips are unavailable"))
        output = [["type":"message","content":[["type":"output_text","text":"Finished"]]]]
      }
      return (try JSONSerialization.data(withJSONObject: ["output": output]),
              HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let progress = try await LibraryExploration.run(library, director: director,
      options: .init(replies: 3, audioSeconds: 30)) { _ in }
    #expect(progress.exploration?.answer == "Finished" && progress.exploration?.seconds == 0)
    #expect(progress.saved == 1 && calls == 3)
    #expect(try ConnectionAnalysis.load(library).pairingCount == 1)
    #expect(log.entries.contains { $0.title == "Audio unavailable" })
    #expect(!log.entries.contains { $0.title == "Audio attachment" })
    await #expect(throws: PlayerIssue.self) {
      _ = try await director.describeRecordings(songs, in: library, compareAudio: true) { _ in }
    }
    let input: [Object] = [["role":"user", "content":[["type":"input_audio"]]]]
    await #expect(throws: PlayerIssue.self) { _ = try await director.request(["input":input]) }
    #expect(calls == 3)
  }

  @Test func chatGPTPlanNeverOffersAudioDuringSelection() async throws {
    let record = Song(id: "a", title: "A record", url: URL(fileURLWithPath: #filePath))
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "", web: false, access: .account)
    director.accountToken = { "test" }
    director.transport = { _ in throw PlayerIssue("Unexpected API billing") }
    director.streamTransport = { request in
      let text = String(decoding: try #require(request.httpBody), as: UTF8.self)
      for term in ["\"name\":\"listen\"", "input_audio", "request actual audio", "clip_seconds_available"] {
        #expect(!text.contains(term))
      }
      let args: Object = ["ids":[record.id], "notebook":"Ambient", "reason":"Soft pads"]
      let output: [Object] = [["type":"function_call", "name":"radio.choose_tracks", "call_id":"pick",
                               "arguments":try Director.json(args)]]
      return (try JSONSerialization.data(withJSONObject: ["output":output]),
              HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    _ = try await director.select(catalog: Catalog([record]), instructions: ["Start here"], notes: "",
      history: [], current: nil, excluded: [], queued: [record], clipSeconds: 30)
  }

  @Test func onlyApprovedRecordingsReachASeparateAudioComparison() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let songs = try [track(folder, rate: 44_100, channels: 2), track(folder, rate: 48_000, channels: 1)]
    let url = folder.appendingPathComponent("memory.sqlite")
    let memory = try MusicMemory(url)
    var library = Catalog(songs, memoryURL: url)
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "test", web: true)
    director.descriptionEffort = .high
    var calls = 0
    director.transport = { request in
      calls += 1
      let data = try #require(request.httpBody)
      #expect(!String(decoding: data, as: UTF8.self).contains("private-file"))
      let body = try #require(try JSONSerialization.jsonObject(with: data) as? Object)
      #expect(body["tools"] == nil && body["store"] as? Bool == false)
      let message = try #require((body["input"] as? [Object])?.first)
      if calls == 1 {
        #expect(message["content"] is String)
        #expect(!String(decoding: data, as: UTF8.self).contains("input_audio"))
      } else {
        let content = try #require(message["content"] as? [Object])
        try #require(content.count == 9)
        for (index, song) in songs.enumerated() {
          let start = 1 + index * 4
          #expect((content[start]["text"] as? String)?.contains(song.id) == true)
          for offset in 1...3 {
            let clip = content[start + offset]
            #expect(clip["type"] as? String == "input_audio")
            #expect((clip["format"] as? Object)?["sample_rate"] as? Int == 24_000)
            let payload = try #require(clip["audio_url"] as? String)
            let prefix = "data:audio/pcm;base64,"
            #expect(payload.hasPrefix(prefix))
            let pcm = try #require(Data(base64Encoded: String(payload.dropFirst(prefix.count))))
            #expect(pcm.count == 24_000 * 4 * 2)
            let peak = pcm.withUnsafeBytes { bytes in
              bytes.bindMemory(to: Int16.self)[2000..<6000].max() ?? 0
            }
            let expected = [0, 3276, 9830, 16383][offset]
            #expect(abs(Int(peak) - expected) < 150)
          }
        }
      }
      let rows: [Object] = songs.map {
        ["id": $0.id, "character": calls == 1 ? "Original" : "With audio", "basis": "inferred",
         "tags": [calls == 1 ? "house" : "techno"], "next": ["disco"]]
      }
      let block: Object = ["type": "output_text", "text": try Director.json(rows)]
      let reply: Object = ["output": [["type": "message", "content": [block]] as Object],
                           "usage": ["input_tokens": 1800, "output_tokens": 500]]
      return (try JSONSerialization.data(withJSONObject: reply),
              HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let initial = try await ConnectionAnalysis.run(library, director: director, limit: 100) { _ in }
    #expect(initial.saved == 2 && initial.usage.last?.audioSeconds == nil)
    library.graph = try ConnectionAnalysis.load(library)
    let ids = AudioComparison.candidates(in: library, model: director.model, effort: .high).map(\.id)
    #expect(ids == songs.map(\.id))
    #expect(AudioComparison.candidates(in: library, model: director.model, effort: .low).isEmpty)
    await #expect(throws: PlayerIssue.self) {
      _ = try await ConnectionAnalysis.run(library, director: director, limit: 10, comparisonIDs: ["other"]) { _ in }
    }
    let completed = try await ConnectionAnalysis.run(library, director: director, limit: 10,
                                                     comparisonIDs: ids) { _ in }
    #expect(completed.saved == 2 && completed.usage.last?.audioSeconds == 24)
    #expect(completed.usage.input == 1800)
    #expect(abs(completed.usage.usd - 0.03632) < 1e-9)
    #expect(try memory.descriptionTotals().last?.responseSeconds != nil)
    library.graph = try ConnectionAnalysis.load(library)
    #expect(library.graph.comparedIDs.count == 2 && library.graph.interpreted == 2)
    #expect(library.graph.pendingDescriptions == 0)
    #expect(AudioComparison.candidates(in: library, model: director.model, effort: .high).isEmpty)
    #expect(library.graph.vocabulary.matches("techno").isEmpty)
    for song in songs {
      let profile = try #require(library.graph.profiles[song.id])
      #expect(profile.interpretation?.character == "Original")
      #expect(profile.audioComparison?.character == "With audio")
    }
    #expect(calls == 2)
  }
}
