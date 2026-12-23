import AppKit
import Foundation
import Testing
@testable import FourFourRadio

struct DirectorConversationTests {
  private func song(_ id: String, bpm: Double = 122) -> Song {
    Song(id: id, title: "Song " + id, artist: "Artist", genre: "House", bpm: bpm, duration: 240,
         url: URL(fileURLWithPath: "/fixture/private-track.wav"))
  }

  private func call(_ name: String, _ args: Object) throws -> Object {
    ["type": "function_call", "call_id": UUID().uuidString, "name": name, "arguments": try Director.json(args)]
  }

  private func response(_ request: URLRequest, _ blocks: [Object]) throws -> (Data, URLResponse) {
    (try JSONSerialization.data(withJSONObject: ["output": blocks, "usage": ["input_tokens": 200, "output_tokens": 100]]),
     HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
  }

  @Test @MainActor func DJWorkTestsRecordVerifiedPairsAndOmitPrivateLogData() throws {
    let key = "work-log-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: key))
    defer { defaults.removePersistentDomain(forName: key) }
    let catalog = Catalog([song("a"), song("b")])
    let work = DJWorkLog(defaults)
    let first = work.begin(.research, purpose: "Check the groove") { _ in }
    first(.init(1, RadioIdentity.title, "Instructions", "PRIVATE-INSTRUCTIONS"))
    first(.init(1, "DJ", "save_note", "This was rejected"))
    first(.result(1, tool: "save_note", value: "Invalid key."))
    first(.result(1, tool: "connect_tracks", value: "", object: ["saved":1, "rejected_indices":[0]],
      arguments: ["pairs":[["from":"b","to":"a"],["from":"a","to":"b"]]], library: catalog))
    first(.init(1, "DJ", "listen", "Song b · 5s", data: "PRIVATE-DETAIL"))
    work.finish(Selection(ids: [], reason: "", notes: "", sources: [], activity: "The drum patterns fit."))
    let record = try #require(DJWorkLog(defaults).history.first)
    #expect(record.receipts == ["Saved one pairing · Song a → Song b"])
    #expect(record.clipSeconds == 0)
    let stored = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
    #expect(!stored.contains("PRIVATE") && !stored.contains("rejected"))
    _ = work.begin(.refill, purpose: "Next song") { _ in }
    first(.result(1, tool:"save_note", value:"", object:["saved":"Late callback"]))
    #expect(work.current?.receipts == [])
  }

  @Test @MainActor func singleConversationMenuFindsTheRunningOrLatestWork() {
    let logs = DirectorConversations()
    let station = logs.playback.begin(model: "station")
    station(.init(1, "station", "Reply", "Ready"))
    #expect(logs.initialTab == .playback)
    let library = logs.exploration.begin(model: "library")
    #expect(logs.initialTab == .exploration)
    library(.init(1, "library", "Reply", "Saved"))
    logs.exploration.end("Done")
    #expect(logs.initialTab == .playback)
    logs.playback.end("Done")
    #expect(logs.initialTab == .exploration)
  }

  @Test @MainActor func showsPublicConversationAcrossContextChangesAndWindowReopen() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let lib = Catalog([song("a"), song("b")], memoryURL: dir.appendingPathComponent("library.sqlite"))
    let logs = DirectorConversations(), windows = RadioWindows()
    let window = windows.openConversation(logs)
    #expect(window.isMovable && window.styleMask.contains(.resizable))
    let log = logs.exploration
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "fake-credential", web: false)
    director.transcript = log.begin(model: director.model, reset: true)
    var step = 0
    director.transport = { request in
      step += 1
      switch step {
      case 1:
        return try response(request, [
          ["type": "reasoning", "encrypted_content": "hidden", "summary": [["text":"secret"]]],
          ["type": "message", "phase": "commentary", "content": [["type":"output_text","text":"Looking for rhythm."]]],
          call("list_tracks", ["limit": 12000])])
      case 2:
        await MainActor.run {
          #expect(log.entries.last?.details?.contains("Song b") == true)
          window.close()
        }
        return try response(request, [call("fresh_context", ["handoff": "Try a different era"])])
      default:
        return try response(request, [["type":"message","content":[["type":"output_text","text":"Done."]]]])
      }
    }
    let result = try await LibraryExploration.run(lib, director: director, options: .init(direction: "Surprise me")) { _ in }
    log.end("Done")
    #expect(result.exploration?.answer == "Done.")
    let reopened = windows.openConversation(logs)
    defer { reopened.close() }
    #expect(reopened !== window && logs.tab == .exploration)
    logs.tab = .playback
    #expect(windows.openConversation(logs) === reopened && logs.tab == .playback)
    #expect(windows.openConversation(logs, tab: .exploration) === reopened && logs.tab == .exploration)
    let lines = log.entries
    #expect(lines.map(\.title) == ["Instructions", "Available tools", "Library", "Update", "list_tracks", "list_tracks",
                                  "fresh_context", "fresh_context", "Library", "Reply"])
    #expect(lines.first?.preview == LibraryExploration.brief && lines.last?.preview == "Done.")
    #expect(lines[2].preview == "Surprise me" && lines[3].preview == "Looking for rhythm.")
    let visible = lines.map { $0.summary + ($0.details ?? "") }.joined()
    for secret in ["hidden", "secret", "fake-credential", "/fixture", "input_audio"] {
      #expect(!visible.contains(secret))
    }
    #expect(DirectorMessage.reply(["type":"thinking","thinking":"private"], model:"other", turn:1, library:lib) == nil)
    let stale = log.begin(model: "A")
    let current = log.begin(model: "B", reset: true)
    stale(.init(1, "A", "Update", "Late"))
    for i in 1...505 { current(.init(i, "B", "Update", "Visible")) }
    #expect(log.trimmed && log.entries.count == 500 && log.entries.first?.turn == 6)
    log.clear()
    current(.init(506, "B", "Update", "Late"))
    #expect(log.entries.isEmpty)
  }

  @Test(arguments: [Provider.openAI, .anthropic])
  func playbackGetsOnlyTheCurrentGuideAndCanFollowItOnRefills(provider: Provider) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let lib = Catalog([song("a"), song("b")], memoryURL: dir.appendingPathComponent("library.sqlite"))
    let astra = Director(provider: .openAI, model: "gpt-6.3-astra", key: "test", web: false)
    let writer = try LibraryExploration.Session(lib, director: astra, options: .init())
    _ = try writer.perform("list_tracks", [:])
    _ = try writer.perform("save_note", ["key":"Late jazz", "text":"Try a brass break", "track_ids":["b"]])
    _ = try writer.perform("connect_tracks", ["pairs":[["from":"a","to":"b","reason":"Brass"]]])
    for listener in [true,false] {
      let guide = listener ? "Look up Late jazz." : "Look up Late jazz for a more relaxed exit."
      _ = try writer.perform("save_handoff", ["analysis_handoff":"Private analysis progress",
                                               "playback_guide":guide])
      var reader = Director(provider: provider, model: provider.defaultModel, key: "test", web: false)
      let openAI = provider == .openAI
      var calls = 0
      reader.transport = { request in
        calls += 1
        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
        let tools = try #require(body["tools"] as? [Object])
        #expect(!tools.contains { $0["name"] as? String == "save_handoff" })
        let messages = try #require(body[openAI ? "input" : "messages"] as? [Object])
        let first = try #require(messages.first?["content"] as? String)
        let context = try #require(try JSONSerialization.jsonObject(with: Data(first.utf8)) as? Object)
        let memory = try #require(context["music_memory"] as? Object)
        #expect(memory["playback_guide"] as? String == guide)
        #expect((memory["recent_topics"] as? [Object])?.first?["key"] as? String == "Director · Late jazz")
        #expect(context["listener_messages_oldest_first"] as? [String] == ["Keep it mellow"])
        #expect(context["set_plan"] as? String == "Go easy")
        #expect(!first.contains("Private analysis progress") && !first.contains("analysis_handoff"))
        let prompt = try #require(body[openAI ? "instructions" : "system"] as? String)
        #expect(!prompt.contains(guide) && prompt.contains("playback_guide"))
        if calls == 2 {
          #expect(try Director.json(messages).contains("eligible_tracks"))
        }
        let name = calls == 1 ? "recall_notes" : "choose_tracks"
        let args: Object = calls == 1 ? ["query":"Late jazz"] :
          ["ids":["b"], "reason":"Brass break", "notebook":"Evening"]
        let block: Object = try openAI ? call(name,args) :
          ["type":"tool_use", "id":"\(calls)", "name":name, "input":args]
        return (try JSONSerialization.data(withJSONObject:[openAI ? "output" : "content":[block]]),
          HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
      let choice = try await reader.select(catalog: lib, instructions:["Keep it mellow"], notes:"",
        history:[], current:nil, excluded:[], listenerTurn:listener, setPlan:"Go easy")
      #expect(calls == 2 && choice.ids == ["b"])
    }
  }

  @Test(arguments: [Provider.openAI, .anthropic])
  func automaticRefillKeepsListeningEvidenceBesideRecentPairings(provider: Provider) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("library.sqlite")
    let a = song("a"), b = song("b")
    let library = Catalog([a,b,song("c")], memoryURL: file)
    let db = try MusicMemory(file)
    for id in ["a", "b", "c"] {
      _ = try db.save(["key":"Heard \(id)", "source":"Mono clip", "text":"Keep the break on \(id)",
                       "track_ids":[id], "tags":["preserve"]], known:[id])
    }
    for i in 0..<8 {
      let ids = ["a", i == 0 ? "b" : "x\(i)"]
      _ = try db.save(["key":"Pair \(i)", "source":"Notebook", "text":"Link \(i)",
                       "track_ids":ids, "tags":["play-next"]], known:Set(ids))
    }
    var director = Director(provider:provider, model:provider.defaultModel, key:"fixture", web:false)
    let openAI = provider == .openAI
    var step = 0
    director.transport = { request in
      step += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let inputs = try #require(body[openAI ? "input" : "messages"] as? [Object])
      let first = try #require(inputs.first?["content"] as? String)
      let context = try #require(try JSONSerialization.jsonObject(with: Data(first.utf8)) as? Object)
      let observations = try #require(context["recording_notes"] as? [Object])
      #expect(observations.compactMap { $0["text"] as? String } == ["Keep the break on a", "Keep the break on b"])
      #expect(observations.first?["source"] as? String == "Mono clip")
      let pairs = try #require(context["pairing_suggestions"] as? [Object])
      #expect(pairs.first?["from"] as? String == "a" && pairs.first?["to"] as? String == "b")
      #expect(pairs.first?["reason"] as? String == "Link 0" && pairs.count == 4)
      let name: String, args: Object
      switch step {
      case 1:
        name = "search_library"
        args = ["title":"Song c"]
      case 2:
        let result = try Director.json(inputs.last!)
        #expect(result.contains("recording_notes") && result.contains("Keep the break on c"))
        name = "preview_transition"
        args = ["from":"b","to":"c"]
      default:
        let result = try Director.json(inputs.last!)
        #expect(result.contains("handover_options") && !result.contains("Keep the break"))
        name = "choose_tracks"
        args = ["ids":["c"],"reason":"Try that break","notebook":"Evening"]
      }
      let block: Object = try openAI ? call(name,args) :
        ["type":"tool_use","id":"\(step)","name":name,"input":args]
      return (try JSONSerialization.data(withJSONObject:[openAI ? "output" : "content":[block]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let selection = try await director.select(catalog:library, instructions:["Keep playing"], notes:"",
      history:[], current:a, excluded:["a"], queued:[b], listenerTurn:false)
    #expect(step == 3 && selection.ids == ["c"])
  }

  @Test @MainActor func fullCatalogueThenTargetedSearchPreviewAndQueueRevision() async throws {
    let a = song("a"), b = song("b"), c = song("c", bpm: 89)
    let library = Catalog([a,b,c,song("d"),song("e")])
    let log = DirectorLog()
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "fake-key", web: true)
    director.transcript = log.begin(model: director.model)
    var step = 0
    director.transport = { request in
      step += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let tools = try #require(body["tools"] as? [Object])
      let names = tools.compactMap { $0["name"] as? String }
      #expect(names.contains("preview_transition") && !names.contains("listen"))
      let inputs = try #require(body["input"] as? [Object])
      switch step {
      case 1:
        #expect(tools.contains { $0["type"] as? String == "web_search" })
        #expect(try AstraPayload.developer(body).contains("personal radio station"))
        let first = try #require(inputs.first { $0["role"] as? String == "user" }?["content"] as? String)
        #expect(first.contains("Reach for dub") && first.contains("scheduled_mix"))
        return try response(request, [call("list_tracks", ["limit": 12_000])])
      case 2:
        let list = try #require(inputs.last?["output"] as? String)
        #expect(list.contains("Song c") && !list.contains("Song d") && !list.contains("Song b"))
        return try response(request, [call("search_library", ["title": "Song c"])])
      case 3: return try response(request, [call("search_library", ["title": "Song e"])])
      case 4: return try response(request, [call("preview_transition", ["from":"a", "to":"b"]),
                                            call("preview_transition", ["from":"a", "to":"c"])])
      default:
        let previews = try inputs.suffix(2).map { item -> Object in
          let value = try #require(item["output"] as? String)
          return try #require(try JSONSerialization.jsonObject(with: Data(value.utf8)) as? Object)
        }
        #expect(previews[0]["basis"] as? String == "scheduled" && previews[0]["bars"] as? Int == 16)
        #expect(previews[1]["within_tempo_range"] as? Bool == false && previews[1]["bars"] == nil)
        return try response(request, [call("choose_tracks", [
          "ids":["c","b"], "timing":"now", "queue_action":"replace", "set_plan":"Keep the groove spare",
          "notebook":"Warm", "reason":"Change gears", "handovers":[["id":"c","style":"fade"]]])])
      }
    }
    let selection = try await director.select(catalog: library, instructions: ["Surprise me"], notes: "",
      history: [], current: a, excluded: [a.id], recent: ["d"], playback: .init(song: a, position: 16, duration: 240),
      queued: [b], listenerTurn: false, setPlan: "Reach for dub", mixPoints: true,
      placement: .ready(exit: 120, entry: 32, bars: 16))
    #expect(step == 5 && selection.timing == .queued && selection.queueAction == .replace)
    #expect(selection.setPlan == "Keep the groove spare" && selection.ids == ["c","b"])
    #expect(selection.handovers["c"] == .fade)
    #expect(log.entries.last?.preview.contains("Song c") == true)
    #expect(log.entries.last?.details?.contains("replace") == true)
    #expect(log.entries.filter { $0.title == "Instructions" }.count == 1)
  }

  @Test @MainActor func previewCanBeRevisedWithoutChangingTheCurrentSchedule() async throws {
    let a = song("a"), b = song("b")
    let library = Catalog([a,b])
    let log = DirectorLog()
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "fixture", web: false)
    director.transcript = log.begin(model: director.model)
    var step = 0
    director.transport = { request in
      step += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let inputs = try #require(body["input"] as? [Object])
      switch step {
      case 1:
        let tools = try #require(body["tools"] as? [Object])
        for name in ["choose_tracks","preview_transition"] {
          let parameters = try #require(tools.first { $0["name"] as? String == name }?["parameters"] as? Object)
          #expect((parameters["properties"] as? Object)?["mix_intents"] != nil)
        }
        return try response(request, [call("preview_transition", [
          "from":"a", "to":"b", "mix_intents":[["id":"a","exit_before":5] as Object]])])
      case 2:
        #expect((inputs.last?["output"] as? String)?.contains("deadline has passed") == true)
        return try response(request, [call("choose_tracks", ["ids":["b"], "reason":"test", "notebook":"",
          "mix_intents":[["id":"a","play_through":122,"exit_before":101] as Object]])])
      default:
        #expect((inputs.last?["output"] as? String)?.contains("Timing conflicts") == true)
        let edits: [Object] = [
          ["id":"a","play_through":128,"exit_before":201,"preferred_overlap_bars":16],
          ["id":"b","enter_after":18,"protect":[["start":76,"end":92]]]]
        return try response(request, [call("choose_tracks", ["ids":["b"], "reason":"Keep the hook", "notebook":"",
          "mix_intents":edits])])
      }
    }
    let choice = try await director.select(catalog: library, instructions: ["Play on"], notes: "",
      history: [], current: a, excluded: ["a"], playback: .init(song:a, position:16, duration:240),
      queued: [b], mixPoints:true, placement:.ready(exit:120, entry:32, bars:32))
    #expect(step == 3)
    let timing = try #require(choice.mixIntents["a"])
    #expect(timing.earliestExit == 128 && timing.overlapBars == 16)
    let incoming = try #require(choice.songs(in: library).first)
    #expect(incoming.mixIntent.enterAfter == 18 && incoming.mixIntent.protected == [76..<92])
    #expect(log.entries.last?.preview.contains("protect") == true)
    #expect(a.mixIntent == MixIntent() && b.mixIntent == MixIntent())
  }

  @Test func timingIsBoundedToKnownRecordings() throws {
    let known = ["a": song("a")]
    let invalid: [Object] = [
      ["id":"missing"], ["id":"a","play_through":241], ["id":"a","exit_before":true],
      ["id":"a","enter_after":-2], ["id":"a","preferred_overlap_bars":0],
      ["id":"a","protect":[["start":60,"end":58]]],
      ["id":"a","enter_after":52,"protect":[["start":40,"end":80]]]]
    for row in invalid {
      #expect(throws: PlayerIssue.self) { try MixIntent.parse([row], allowed: known) }
    }
    let timing = MixIntent(protected:[78..<100, 56..<62])
    #expect(timing.speechRoom(at:60,rate:1) == 0)
    #expect(timing.speechRoom(at:62,rate:1) == 16)
    #expect(timing.speechRoom(at:64,rate:1.05) < 14)
    #expect(timing.speechRoom(at:100,rate:1).isInfinite)
  }

  @Test func staleChoiceCannotReplayARecordOrInterruptAnActiveMix() {
    let a = song("a"), b = song("b"), c = song("c"), d = song("d")
    let play = UUID()
    var state = OutputState(head: .init(playID: play, song: a), upcoming: [b])
    func change(_ action: QueueAction, now: Bool, paused: Bool = false) -> DirectedQueue {
      DirectedQueue([c,b,a,c,d], action: action, immediate: now, origin: play, state: state,
                    paused: paused, unavailable: ["d"])
    }
    let append = change(.append, now: false)
    #expect(append.songs.map(\.id) == ["c"] && !append.replace && append.replacement == nil)
    let update = change(.replace, now: true)
    #expect(update.immediate && update.replace && update.replacement?.id == "c")
    #expect(!change(.replace, now: true, paused: true).immediate)
    state.head.mix = "Beat mix"
    state.head.incoming = b
    let active = change(.replace, now: true)
    #expect(!active.immediate && active.songs.map(\.id) == ["c"])
    state.head = .init(playID: UUID(), song: b)
    let late = DirectedQueue([a,b,c], action: .replace, immediate: true, origin: play, state: state,
                             paused: false, unavailable: ["a"])
    #expect(late.songs.map(\.id) == ["c"] && !late.immediate)
  }
}
