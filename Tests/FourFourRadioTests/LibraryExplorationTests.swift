import Foundation
import Testing
@testable import FourFourRadio

struct LibraryExplorationTests {
  private func library(_ dir: URL) throws -> Catalog {
    let path = URL(fileURLWithPath: #filePath)
    var lib = Catalog([
      Song(id: "a", title: "Unrelated one", artist: "Left", genre: "House", bpm: 120, url: path),
      Song(id: "b", title: "Other side", artist: "Right", genre: "Ambient", bpm: 85, url: path),
      Song(id: "c", title: "Another track", artist: "Outside", genre: "Jazz", url: path),
      Song(id: "bad", title: "Unrelated one (Acapella)", artist: "Left", genre: "House", url: path)
    ], memoryURL: dir.appendingPathComponent("library.sqlite"))
    lib.graph = try ConnectionAnalysis.load(lib)
    return lib
  }

  private func function(_ id: String, _ name: String, _ args: Object) throws -> Object {
    ["type": "function_call", "call_id": id, "name": name, "arguments": try Director.json(args)]
  }

  @Test func fullListPagingAndNotebookReuseDoNotNeedBatches() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "test", web: false)
    let session = try LibraryExploration.Session(library(dir), director: director, options: .init())
    let start = try session.perform("list_tracks", ["columns": ["title", "genre", "bpm"], "limit": 2])
    #expect(start["columns"] as? [String] == ["id","title","genre","bpm"])
    #expect(start["total_matches"] as? Int == 3)
    #expect(start["next_offset"] as? Int == 2)
    let last = try session.perform("list_tracks", ["offset":2])
    #expect(last["next_offset"] == nil)
    #expect((last["rows"] as? [[String]])?.first?.first == "c")
    let pair = ["from":"a", "to":"b", "reason":"A new direction"]
    _ = try session.perform("connect_tracks", ["pairs":[pair,pair]])
    let saved = try session.perform("save_note", ["key":"Ideas","text":"Musical shorthand"])
    let key = try #require(saved["saved"] as? String)
    _ = try session.perform("save_note", ["key":key,"text":"Updated shorthand"])
    #expect(try session.memory.count() == 2)
    #expect(try session.memory.recall(query:"updated").count == 1)
    #expect(try session.memory.connectionNotes().count == 1)
    let found = try session.perform("explore_connections", ["seed_id":"a", "route":"notebook"])
    #expect((found["tracks"] as? [Object])?.first?["id"] as? String == "b")
    #expect(session.activity.pairs == 1 && session.activity.notes == 1)
  }

  @Test func newRunKeepsSavedWorkButStartsAFreshConversation() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "test", web: false)
    let first = try LibraryExploration.Session(library(dir), director: director,
      options: .init(direction: "First request", audioSeconds: 30, webSearch: true))
    _ = try first.perform("list_tracks", [:])
    _ = try first.perform("connect_tracks", ["pairs": [["from":"a","to":"b","reason":"Pivot"]]])
    _ = try first.perform("save_note", ["key":"Colour","text":"Deep pads","track_ids":["b"]])
    let next = try LibraryExploration.Session(library(dir), director: director, options: .init())
    let opening = try next.opening(replies: 12)
    let content = try #require(opening["content"] as? String)
    let request = try #require(try JSONSerialization.jsonObject(with: Data(content.utf8)) as? Object)
    #expect(request["saved_pairs"] as? Int == 1 && request["notebook_entries"] as? Int == 2)
    #expect(request["listener_request"] == nil && request["your_handoff"] == nil)
    #expect(request["clip_seconds_available"] == nil && !next.options.webSearch)
    #expect(next.activity.records == 0 && next.activity.pairs == 0 && next.activity.notes == 0)
    let recall = try next.perform("recall_notes", ["query":"Deep pads"])
    #expect((recall["notes"] as? [Object])?.first?["text"] as? String == "Deep pads")
    let page = try next.perform("list_tracks", [:])
    #expect(page["total_matches"] as? Int == 3)
  }

  private func response(_ request: URLRequest, _ output: [Object]) throws -> (Data, URLResponse) {
    let data: Object = ["output": output, "usage": ["input_tokens": 1200, "output_tokens": 50]]
    return (try JSONSerialization.data(withJSONObject: data),
            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
  }

  private func context(_ opening: Object) throws -> Object {
    let text = try #require(opening["content"] as? String)
    return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
  }

  @Test func coverageSeparatesListedAnnotatedAndConnectedTracks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let director = Director(provider: .openAI, model: "fixture", key: "test", web: false)
    let session = try LibraryExploration.Session(library(dir), director: director, options: .init())
    _ = try session.perform("list_tracks", [:])
    #expect(try session.coverage()["library"] as? [Int] == [3,0,0,0,0,0])
    _ = try session.perform("save_note", ["key":"Versions", "text":"Two intros", "track_ids":["a","b"]])
    _ = try session.perform("connect_tracks", ["pairs":[["from":"a","to":"b","reason":"Dub"],
          ["from":"a","to":"c","reason":"Detour"],["from":"a","to":"c","reason":"Updated"]]])
    _ = try session.memory.save(["key":"Old", "source":"Old", "text":"Unavailable",
      "tags":["play-next"], "track_ids":["b","bad"]], known:["b","bad"])
    let coverage = try session.coverage()
    #expect(coverage["library"] as? [Int] == [3,2,3,1,1,0])
    let areas = try #require(coverage["selected_exact_genres"] as? [String:[Int]])
    #expect(areas["House"] == [1,1,1,1,1,0] && areas["Jazz"] == [1,0,1,0,0,0])
  }

  @Test(arguments: [Provider.openAI, .anthropic])
  func adviceIsSavedPerLibraryWithoutAnExtraRequestOrAChangeToPlayback(provider: Provider) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let lib = try library(dir)
    let db = try MusicMemory(lib.memoryURL!)
    try db.saveHandoff(analysis:"Previous position", playback:"Use dub versions.")
    #expect(try LibraryExploration.Review.display(in: db)?.summary == "Previous position")
    var director = Director(provider:provider, model:provider.defaultModel, key:"test", web:false)
    var calls = 0
    let advice = "House has plenty of routes. Try ten minutes of jazz clips to check the drum entrances."
    director.transport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let openAI = provider == .openAI
      let inputs = try #require(body[openAI ? "input" : "messages"] as? [Object])
      let opening = try context(try #require(inputs.first))
      #expect((opening["last_reply"] as? String)?.contains("next_analysis") == true)
      #expect(opening["coverage"] != nil && opening["previous_next_analysis"] == nil)
      let args: Object = ["analysis_handoff":"Jazz page 2", "summary":"Saved house links.", "next_analysis":advice]
      let block: Object = try openAI ? function("finish","save_handoff",args) :
        ["type":"tool_use","id":"finish","name":"save_handoff","input":args]
      return (try JSONSerialization.data(withJSONObject:[openAI ? "output" : "content":[block]]),
              HTTPURLResponse(url:request.url!, statusCode:200, httpVersion:nil, headerFields:nil)!)
    }
    _ = try await LibraryExploration.run(lib, director:director, options:.init(replies:1)) { _ in }
    #expect(calls == 1)
    let next = try LibraryExploration.Session(lib, director:director, options:.init())
    let saved = try #require(try next.memory.analysisReview())
    #expect(saved.nextAnalysis == advice && saved.model == director.model && saved.summary == "Saved house links.")
    #expect(try context(next.opening(replies:10))["previous_next_analysis"] as? String == advice)
    #expect(try db.guidance()?.playback == "Use dub versions.")
    #expect(try db.count() == 0)
    _ = try next.perform("save_handoff", ["analysis_handoff":"In progress", "next_analysis":"Incomplete"])
    #expect(try db.analysisReview() == saved)
    #expect(try MusicMemory(dir.appendingPathComponent("other.sqlite")).analysisReview() == nil)
  }

  @Test func build58HandoffKeepsOlderRecentSavesWithoutGuessingWhatTheTextCovered() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let lib = try library(dir)
    let old = try MusicMemory(lib.memoryURL!)
    let director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "test", web: false)
    for i in 1...103 {
      if i == 73 { try old.saveHandoff(analysis: "72 pairings. Try new wave.", playback:"Play the dub.") }
      _ = try old.save(["key":"Pair · \(i)", "text":"Drum change", "tags":["play-next"],
        "source":"Track \(i) → Next", "track_ids":["a","b"]], known:["a","b"])
    }
    let next = try LibraryExploration.Session(lib, director: director, options:.init())
    let opening = try context(next.opening(replies:5))
    #expect(opening["analysis_handoff"] as? String == "72 pairings. Try new wave.")
    let entries = try #require((opening["saved_work"] as? Object)?["entries"] as? [Object])
    #expect(entries.count == 64 && entries.allSatisfy { $0["may_overlap_handoff"] as? Bool == true })
    let titles = Set(entries.compactMap { $0["pair"] as? String })
    #expect((73...103).allSatisfy { titles.contains("Track \($0) → Next") })
    _ = try next.perform("save_handoff", ["analysis_handoff":"Done with new wave."])
    let later = try LibraryExploration.Session(lib, director: director, options:.init())
    #expect(try context(later.opening(replies:3))["saved_work"] == nil)
    #expect(try later.memory.guidance()?.playback == "Play the dub.")
    #expect(try later.memory.count() == 103)
  }

  @Test func onlyAcknowledgedChangesLeaveTheRecoveryList() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let lib = try library(dir)
    let director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "test", web: false)
    func session() throws -> LibraryExploration.Session {
      try LibraryExploration.Session(lib, director: director, options:.init())
    }
    let first = try session()
    _ = try first.perform("save_handoff", ["analysis_handoff":"Earlier", "playback_guide":"Quiet"])
    _ = try first.perform("list_tracks", [:])
    for i in 1...65 {
      _ = try first.perform("save_note", ["key":"idea\(i)", "text":"Consider breaks."])
    }
    let pair = ["from":"a", "to":"b", "reason":"Ambient exit"]
    _ = try first.perform("connect_tracks", ["pairs":[pair,pair,["from":"b","to":"bad","reason":"Invalid"]]])
    #expect(try first.memory.pendingCount() == 66)
    let next = try session()
    let info = try context(next.opening(replies:3))
    let work = try #require(info["saved_work"] as? Object)
    #expect(work["total"] as? Int == 66 && work["next_offset"] as? Int == 64)
    let rows = try #require(work["entries"] as? [Object])
    #expect(rows.first?["track_ids"] as? [String] == ["a","b"])
    #expect(rows.allSatisfy { $0["may_overlap_handoff"] == nil })
    _ = try first.perform("save_note", ["key":"idea65", "text":"New version after opening."])
    _ = try next.perform("save_handoff", ["analysis_handoff":""])
    #expect(try next.memory.pendingCount() == 66)
    _ = try next.perform("save_handoff", ["analysis_handoff":"Covered first page."])
    // The two unseen notes and the concurrent revision must remain.
    #expect(try next.memory.pendingCount() == 3)
    let last = try session()
    _ = try last.opening(replies:4)
    let page = try last.perform("review_saved_work", ["offset":0])
    #expect((page["entries"] as? [Object])?.first?["note_key"] as? String == "Director · idea65")
    _ = try last.perform("save_handoff", ["analysis_handoff":"Ready"])
    #expect(try last.memory.pendingCount() == 0)
    #expect(try last.memory.count() == 66 && last.memory.guidance()?.playback == "Quiet")
  }

  @Test func networkRecoveryKeepsResultsWithoutReplayingWritesAndStopsAtTheBudget() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let lib = try library(dir)
    var director = Director(provider:.openAI, model:"gpt-6.3-astra", key:"test", web:false)
    var calls = 0, waits = [Int]()
    director.transport = { request in
      calls += 1
      switch calls {
      case 1: return try response(request, [function("lookup","list_tracks",[:])])
      case 2: return try response(request, [function("save","connect_tracks",
        ["pairs":[["from":"a","to":"b","reason":"Dub chords"]]])])
      case 3: throw URLError(.networkConnectionLost)
      case 4: return (Data(), HTTPURLResponse(url:request.url!,statusCode:503,httpVersion:nil,headerFields:nil)!)
      default:
        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
        let turns = try #require(body["input"] as? [Object])
        #expect(turns.filter { $0["type"] as? String == "function_call_output" && $0["call_id"] as? String == "save" }.count == 1)
        #expect((turns.last?["content"] as? String)?.contains("last reply") == true)
        return try response(request, [function("end", "save_handoff", [
          "analysis_handoff":"Dub done.", "summary":"One pair saved."])])
      }
    }
    let finished = try await LibraryExploration.run(lib, director:director, options:.init(replies:5),
      waitToRetry:{ waits.append($0) }) { _ in }
    #expect(calls == 5 && waits == [2,8] && finished.usage.responses == 3)
    #expect(finished.exploration?.retries == 2 && finished.exploration?.unreportedWrites == 0)
    #expect(try MusicMemory(lib.memoryURL!).connectionNotes().count == 1)
    for budget in [1,2,9] {
      calls = 0
      director.transport = { _ in calls += 1; throw URLError(.timedOut) }
      await #expect(throws: URLError.self) {
        _ = try await LibraryExploration.run(lib, director:director, options:.init(replies:budget),
          waitToRetry:{ _ in }) { _ in }
      }
      #expect(calls == min(budget,3))
    }
    calls = 0
    await #expect(throws: CancellationError.self) {
      _ = try await LibraryExploration.run(lib, director:director, options:.init(replies:10),
        waitToRetry:{ _ in throw CancellationError() }) { _ in }
    }
    #expect(calls == 1)
    #expect(!LibraryExploration.canRetry(URLError(.cancelled)))
    #expect(!LibraryExploration.canRetry(URLError(.serverCertificateUntrusted)))
    #expect(!LibraryExploration.canRetry(PlanFailure(["code":"subscription_sharing_usage_limit_exceeded"])))
  }

  @Test func handoffSurvivesCancellationAndResumesAfterTheLibraryReshuffles() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let lib = try library(dir)
    let handoff = "Finished a and b. Continue at offset 2 with no filters."
    let guide = "Look up Floating to find the dub chords."
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "test", web: false)
    var calls = 0
    director.transport = { request in
      calls += 1
      switch calls {
      case 1: return try response(request, [function("list", "list_tracks", ["limit":2])])
      case 2:
        return try response(request, [
          function("checkpoint", "save_handoff", ["analysis_handoff":handoff, "playback_guide":guide]),
          function("music", "save_note", ["key":"Floating", "text":"Dub chords", "track_ids":["b"]])
        ])
      default: throw CancellationError()
      }
    }
    await #expect(throws: CancellationError.self) {
      _ = try await LibraryExploration.run(lib, director: director,
        options: .init(direction:"Yesterday's request", replies:4, audioSeconds:30, webSearch:true)) { _ in }
    }
    let reopened = Catalog(Array(lib.songs.reversed()), memoryURL: lib.memoryURL)
    let next = try LibraryExploration.Session(reopened, director: director, options: .init(direction:"New idea"))
    let message = try context(next.opening(replies: 5))
    #expect(message["analysis_handoff"] as? String == handoff)
    #expect(message["playback_guide"] as? String == guide)
    #expect(message["listener_request"] as? String == "New idea")
    #expect(message["clip_seconds_available"] == nil && message["your_handoff"] == nil)
    #expect(message["recent_note_keys"] as? [String] == ["Director · Floating"])
    let page = try next.perform("list_tracks", ["offset":2])
    #expect((page["rows"] as? [[String]])?.map { $0[0] } == ["c"])
    #expect(try next.memory.count() == 1)
    #expect(try next.memory.recall(query:"offset").isEmpty)
    #expect(try MusicMemory(dir.appendingPathComponent("other.sqlite")).guidance() == nil)
    let invalid: [Object] = [
      ["analysis_handoff":"  "], ["analysis_handoff":"partial", "playback_guide":""],
      ["analysis_handoff":"partial", "playback_guide":String(repeating:"a", count:2001)],
      ["analysis_handoff":String(repeating:"a", count:4001), "playback_guide":"partial"]
    ]
    for args in invalid {
      #expect(try next.perform("save_handoff", args)["error"] != nil)
    }
    #expect(try next.memory.guidance() == .init(analysis: handoff, playback: guide))
    _ = try next.perform("save_handoff", ["analysis_handoff":"Try B sides"])
    _ = try next.perform("fresh_context", ["handoff":"Within this run only"])
    let fresh = try context(next.opening(replies: 2, handoff: next.takeHandoff()))
    #expect(fresh["analysis_handoff"] as? String == "Try B sides")
    #expect(fresh["your_handoff"] as? String == "Within this run only")
    #expect(try next.memory.guidance() == .init(analysis:"Try B sides", playback:guide))
  }

  @Test func handoffAndFinalPairShareTheLastReplyWithoutAnotherCharge() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let lib = try library(dir)
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "test", web: false)
    var calls = 0
    director.transport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let tools = try #require(body["tools"] as? [Object])
      #expect(tools.contains { $0["name"] as? String == "save_handoff" })
      if calls == 1 { return try response(request, [function("list", "list_tracks", [:])]) }
      let turns = try #require(body["input"] as? [Object])
      #expect((turns.last?["output"] as? String)?.contains("last_reply") == true)
      return try response(request, [
        function("final", "save_handoff", ["analysis_handoff":"Continue with jazz",
          "playback_guide":"Try Floating for a quieter mix.", "summary":"Found a bridge."]),
        function("link", "connect_tracks", ["pairs":[["from":"a","to":"b","reason":"Suspended chords"]]])
      ])
    }
    let result = try await LibraryExploration.run(lib, director: director, options: .init(replies:2)) { _ in }
    #expect(calls == 2 && result.usage.responses == 2)
    #expect(result.exploration?.answer == "Found a bridge.")
    #expect(result.exploration?.reachedLimit == false && result.exploration?.handoffs == 1)
    #expect(result.exploration?.updatedGuide == true && result.exploration?.pairs == 1)
    let db = try MusicMemory(lib.memoryURL!)
    #expect(try db.connectionNotes().count == 1)
    #expect(try db.guidance()?.analysis == "Continue with jazz")
    #expect(try db.pendingCount() == 0 && result.exploration?.unreportedWrites == 0)
  }

  @Test @MainActor func analysisPreferencesSurviveARunAndRelaunchWithoutRepeatingThePrompt() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "radio-analysis-settings-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: dir)
    }
    defaults.set(true, forKey: "folderMode")
    defaults.set("gpt-6.3-astra", forKey: "model.OpenAI")
    let station = Station(defaults: defaults, directorFactory: {
      var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "fixture", web: false)
      director.transport = { request in
        let body = try #require(try JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
        let messages = try #require(body["input"] as? [Object])
        #expect(try !AstraPayload.developer(body).isEmpty)
        let opening = try #require(messages.first { $0["role"] as? String == "user" }?["content"] as? String)
        let info = try #require(try JSONSerialization.jsonObject(with:Data(opening.utf8)) as? Object)
        #expect(info["clip_seconds_available"] as? Int == 1_800)
        #expect(info["responses_available"] as? Int == 100)
        #expect(info["listener_request"] as? String == "Look for dub")
        #expect((body["tools"] as? [Object])?.contains { $0["type"] as? String == "web_search" } == true)
        return try response(request, [["type":"message", "content":[["type":"output_text","text":"All done."]]]])
      }
      return director
    })
    station.catalog = try library(dir)
    let settings = station.analysisSettings
    #expect(settings.requests == "12" && !settings.webSearch && settings.audioSeconds == 0)
    #expect(settings.batchSize == 100 && station.playbackClipSeconds == 0)
    settings.requests = "100"
    settings.batchSize = Int.max
    settings.direction = "Look for dub"
    settings.webSearch = true
    settings.audioSeconds = 1_800
    station.setPlaybackClipSeconds(12)
    let run = settings.options(canSendClips: station.canSendClips)
    station.buildConnections(usingModel:true, limit:run.replies, exploration:run)
    #expect(settings.direction.isEmpty)
    for _ in 0..<200 where station.connectionProgress != nil {
      try await Task.sleep(for:.milliseconds(10))
    }
    #expect(station.connectionReport?.directorAnswer == "All done.")
    #expect(station.analysisReview?.summary == "All done." && station.analysisReview?.nextAnalysis == nil)
    #expect(settings.requests == "100" && settings.audioSeconds == 1_800 && settings.webSearch)
    let restored = Station(defaults:try #require(UserDefaults(suiteName:suite)))
    let next = restored.analysisSettings.options(canSendClips:restored.canSendClips)
    #expect(next.direction.isEmpty && next.replies == 100 && next.webSearch)
    #expect(restored.analysisSettings.batchSize == Int.max && next.audioSeconds == 1_800)
    #expect(restored.playbackClipSeconds == 12 && !restored.web)
    restored.analysisSettings.requests = ""
    #expect(restored.analysisSettings.options(canSendClips:true).replies == 0)
    restored.analysisSettings.webSearch = false
    restored.analysisSettings.audioSeconds = 0
    restored.setPlaybackClipSeconds(0)
    let reopened = Station(defaults:defaults)
    #expect(reopened.analysisSettings.requests == "100")
    #expect(!reopened.analysisSettings.webSearch && reopened.analysisSettings.audioSeconds == 0)
    #expect(reopened.playbackClipSeconds == 0)
  }

  @Test @MainActor func modelCapabilitiesGateSavedAudioAndReplacingTheKeyClearsIt() throws {
    let suite = "radio-model-allowances-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:suite))
    defer { defaults.removePersistentDomain(forName:suite) }
    defaults.set(true, forKey:"folderMode")
    defaults.set("gpt-6.3-astra", forKey:"model.OpenAI")
    let station = Station(defaults:defaults)
    station.analysisSettings.audioSeconds = 3_600
    station.setPlaybackClipSeconds(30)
    func switchModel(_ name:String, key:String = "") {
      station.applyModel(provider:.openAI, access:.apiKey, profile:"", model:name, key:key, remember:false)
    }
    switchModel("gpt-6.2-sol")
    #expect(station.playbackClipSeconds == 0)
    #expect(station.analysisSettings.options(canSendClips:station.canSendClips).audioSeconds == 0)
    switchModel("gpt-6.3-astra")
    #expect(station.analysisSettings.audioSeconds == 3_600 && station.playbackClipSeconds == 30)
    switchModel("gpt-6.3-astra", key:"new-fixture")
    let restored = Station(defaults:defaults)
    #expect(restored.analysisSettings.audioSeconds == 0 && restored.playbackClipSeconds == 0)
  }

  @Test(arguments: [true, false]) @MainActor
  func analysisKeepsItsOwnPermissionsAndModelDuringPlaybackChanges(search: Bool) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "radio-analysis-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: dir)
    }
    defaults.set(true, forKey: "folderMode")
    let original = "gpt-6.3-astra"
    defaults.set(original, forKey: "model.OpenAI")
    let station = Station(defaults: defaults, directorFactory: {
      var director = Director(provider: .openAI, model: original, key: "test", web: !search)
      director.transport = { request in
        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
        let tools = try #require(body["tools"] as? [Object])
        #expect(tools.contains { ($0["type"] as? String) == "web_search" } == search)
        #expect(body["model"] as? String == original)
        #expect(!tools.contains { ($0["name"] as? String) == "listen" })
        return try response(request, [["type": "message", "content": [["type":"output_text","text":"Finished."]]]])
      }
      return director
    })
    station.catalog = try library(dir)
    station.setDiscovery(web: !search, beatport: false)
    station.setPlaybackClipSeconds(30)
    #expect(station.playbackClipSeconds == 30)
    station.buildConnections(usingModel: true, limit: 2, exploration: .init(replies: 2, webSearch: search))
    station.setDiscovery(web: search, beatport: search)
    station.applyModel(provider: .openAI, access: .apiKey, profile: "", model: "gpt-6.2-sol",
                       key: "", remember: false)
    #expect(station.analysisModel == original && station.playbackClipSeconds == 0)
    #expect(station.web == search && station.beatportDiscovery == search)
    for _ in 0..<200 where station.connectionProgress != nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(station.connectionProgress == nil && station.analysisModel == nil)
    let report = try #require(station.connectionReport)
    #expect(report.directorAnswer == "Finished." && !report.warning)
  }

  @Test func directorCanChooseItsOwnOrderAndEndBeforeBudget() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    var lib = try library(dir)
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "", web: false, access: .account)
    director.descriptionEffort = .high
    director.accountToken = { "test" }
    var calls = 0
    director.streamTransport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      #expect((body["reasoning"] as? Object)?["effort"] as? String == "high")
      #expect(body["stream"] as? Bool == true && body["store"] as? Bool == false)
      #expect(body["tool_choice"] == nil)
      #expect(body["instructions"] as? String == LibraryExploration.brief)
      let namespace = try #require((body["tools"] as? [Object])?.first)
      #expect(namespace["name"] as? String == "radio")
      let names = try #require(namespace["tools"] as? [Object]).compactMap { $0["name"] as? String }
      #expect(names.contains("list_tracks") && names.contains("connect_tracks"))
      #expect(!names.contains("listen") && !names.contains("choose_tracks"))
      let ins = try #require(body["input"] as? [Object])
      let all = try Director.json(ins)
      #expect(!all.contains("/Users/") && !all.contains("Acapella") && !all.contains("input_audio"))
      switch calls {
      case 1:
        #expect(!all.contains("Unrelated one") && all.contains("Find surprises"))
        return try response(request, [function("1", "radio.list_tracks", ["genre": ["house","ambient"]])])
      case 2:
        #expect(all.contains("Unrelated one") && all.contains("Other side") && !all.contains("Another track"))
        return try response(request, [
          function("2", "connect_tracks", ["pairs": [
            ["from":"a","to":"b","reason":"Let the chord linger as the drums vanish."],
            ["from":"a","to":"a","reason":"self"],
            ["from":"a","to":"bad","reason":"blocked"],
            ["from":"a","to":"c","reason":"not yet supplied"]]]),
          function("3", "save_note", ["key":"Floating", "source":"musical inference", "text":"Chords", "track_ids":["b"]]),
          function("4", "listen", ["id":"b", "start_seconds":0, "seconds":4])])
      case 3:
        #expect(all.contains("rejected_indices") && all.contains("Floating") && all.contains("seconds_left"))
        return try response(request, [function("5", "fresh_context", ["handoff":"Try a new idea"])])
      default:
        #expect(ins.count == 1 && all.contains("Try a new idea") && !all.contains("Unrelated one"))
        return try response(request, [["type":"message", "content":[["type":"output_text","text":"A lovely pivot."]]]])
      }
    }
    let outcome = try await LibraryExploration.run(lib, director: director, options: .init(direction:"Find surprises")) { _ in }
    #expect(calls == 4 && outcome.usage.responses == 4)
    #expect(outcome.exploration?.pairs == 1 && outcome.exploration?.notes == 1)
    #expect(outcome.exploration?.answer == "A lovely pivot.")
    #expect(outcome.skipped == 0 && outcome.timing?.contains("left") == false)
    let memory = try MusicMemory(lib.memoryURL!)
    #expect(try memory.descriptionTotals().responses == 4)
    #expect(try memory.connectionNotes().count == 1)
    #expect(try memory.count() == 2)
    lib.graph = try ConnectionAnalysis.load(lib)
    #expect(lib.graph.interpreted == 0 && lib.graph.pairingCount == 1)
    let options = lib.graph.connections(from: "a", in: lib, excluding: [], route: .notebook)
    #expect(options.map(\.id) == ["b"])
    #expect(options.first?.reasons.first?.contains("chord linger") == true)
    #expect(lib.graph.connections(from: "b", in: lib, excluding: [], route: .notebook).isEmpty)
    #expect(lib.graph.connections(from: "a", in: lib, excluding: ["b"], route: .notebook).isEmpty)
    #expect(lib.graph.continuation(from: "a", in: lib, route: .notebook,
                                   history: [], excluded: [], count: 1).first?.id == "b")
  }

  @Test func anthropicPreservesConversationAndSavesBeforeLimit() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let lib = try library(dir)
    var director = Director(provider: .anthropic, model: "claude", key: "test", web: false)
    var calls = 0
    var tools: NSArray?
    director.transport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let current = try #require(body["tools"] as? NSArray)
      let content: [Object]
      if calls == 1 {
        tools = current
        content = [["type":"thinking", "signature":"bound", "thinking":"test"],
                   ["type":"tool_use","id":"1","name":"list_tracks","input":["limit":100]]]
      } else {
        #expect(tools == current)
        let messages = try #require(body["messages"] as? [Object])
        #expect(messages.count == 3)
        #expect((messages[1]["content"] as? [Object])?.first?["signature"] as? String == "bound")
        #expect((messages[2]["content"] as? [Object])?.first?["tool_use_id"] as? String == "1")
        content = [["type":"tool_use","id":"2","name":"connect_tracks",
                    "input":["pairs":[["from":"b","to":"c","reason":"Release the tension"]]]]]
      }
      let data: Object = ["content":content, "usage":["input_tokens":1200,"output_tokens":30]]
      return (try JSONSerialization.data(withJSONObject: data),
              HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let outcome = try await LibraryExploration.run(lib, director: director, options: .init(replies:2)) { _ in }
    #expect(calls == 2 && outcome.exploration?.reachedLimit == true)
    #expect(outcome.exploration?.pairs == 1 && outcome.usage.input == 2400)
    #expect(try ConnectionAnalysis.load(lib).pairingCount == 1)
    #expect(throws: PlayerIssue.self) {
      try LibraryExploration.Session(lib, director: director, options: .init(audioSeconds:10))
    }
  }
}
