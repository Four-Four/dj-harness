import AppKit
import SwiftUI
import Testing
@testable import FourFourRadio

struct DJTurnTests {
  private func response(_ request: URLRequest, _ provider: Provider, _ blocks: [Object]) throws -> (Data, URLResponse) {
    let data = try JSONSerialization.data(withJSONObject: [provider == .openAI ? "output" : "content": blocks])
    return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
  }

  @Test(arguments: Provider.allCases)
  func aQuestionCanEndWithAnOrdinaryAnswerWithoutChoosingMusic(_ provider: Provider) async throws {
    var director = Director(provider: provider, model: "fixture", key: "test", web: false)
    let track = Song(id: "a", title: "Rework", url: URL(fileURLWithPath: #filePath))
    let lines = [ChatLine(listener: true, text: "Play house"),
                 ChatLine(listener: false, text: "This is the 1994 rework."),
                 ChatLine(listener: true, text: "Who did it?")]
    director.transport = { request in
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let prompt = try #require((body["instructions"] ?? body["system"]) as? String)
      #expect(prompt.contains("You are the DJ"))
      #expect(!prompt.contains("presenter") && !prompt.contains("lineup"))
      let tools = try #require(body["tools"] as? [Object])
      let schema = try Director.json(tools)
      #expect(!schema.contains("introductions") && !schema.contains("guests"))
      #expect(!schema.contains("\"listen\"") && !schema.contains("save_handoff"))
      let first = try #require(((body["input"] ?? body["messages"]) as? [Object])?.first?["content"] as? String)
      let context = try #require(try JSONSerialization.jsonObject(with: Data(first.utf8)) as? Object)
      #expect((context["conversation"] as? [[String: String]])?[1]["text"] == lines[1].text)
      let answer = "The <cite>producer</cite>.\n\nThe second paragraph."
      let openAI: [Object] = [
        ["type":"message", "phase":"commentary", "content":[["type":"output_text", "text":"Checking"]]],
        ["type":"message", "content":[["type":"output_text","text":answer]]]]
      let claude: [Object] = [["type":"thinking", "thinking":"private"], ["type":"text", "text":answer]]
      return try response(request, provider, provider == .openAI ? openAI : claude)
    }
    let result = try await director.select(catalog: Catalog([track]), instructions: ["Who did it?"], notes: "Set A",
      history: ["a"], current: track, excluded: ["a"], dj: DJTurn(messages: lines, playing: true))
    #expect(result.replyOnly && result.ids.isEmpty && result.notes == "Set A")
    #expect(result.reason == "The producer.\n\nThe second paragraph.")
  }

  @Test func researchAndSilentChoiceShareTheNotebookAndContext() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let path = URL(fileURLWithPath: #filePath)
    let a = Song(id:"a", title:"Night", genre:"Techno", url:path)
    let b = Song(id:"b", title:"Morning", genre:"House", url:path)
    let db = dir.appendingPathComponent("songs.sqlite")
    let catalog = Catalog([b,a], memoryURL: db)
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key:"test", web:false)
    var step = 0
    director.transport = { request in
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let tools = try #require(body["tools"] as? [Object])
      let names = tools.compactMap { $0["name"] as? String }
      #expect(Set(names).count == names.count)
      #expect(Set(["reply","choose_tracks","library_coverage","review_saved_work","listen","list_tracks",
                   "inspect_tracks","connect_tracks","save_note","save_handoff","preview_transition"]).isSubset(of: names))
      let inputs = try #require(body["input"] as? [Object])
      func call(_ name: String, _ args: Object) throws -> Object {
        ["type":"function_call", "call_id": UUID().uuidString, "name":name, "arguments":try Director.json(args)]
      }
      step += 1
      let blocks: [Object]
      switch step {
      case 1: blocks = try [call("list_tracks",[:]), call("library_coverage",[:])]
      case 2:
        let listing = try #require(inputs.compactMap { $0["output"] as? String }.first)
        #expect(listing.contains("research_only_ids"))
        blocks = try [
          call("connect_tracks",["pairs":[["from":"a","to":"b","reason":"Shared piano figure"]]]),
          call("save_note",["key":"Lead","text":"Piano", "track_ids":["b"],"source":"Listener"]),
          call("save_handoff",["analysis_handoff":"Check ambient next","next_analysis":"Review piano intros",
                               "summary":"Two records connected","playback_guide":"Follow the piano."]),
          call("fresh_context",["handoff":"Try b"])]
      case 3:
        #expect(inputs.count == 4)
        #expect(try AstraPayload.station(inputs)["your_handoff"] as? String == "Try b")
        #expect(!inputs.contains { $0["call_id"] != nil })
        blocks = try [call("explore_connections", ["seed_id":"a","route":"notebook"])]
      case 4:
        #expect(try Director.json(inputs).contains("Morning"))
        blocks = try [call("choose_tracks",["ids":["b"], "check_back":["seconds":65,"purpose":"Compare more piano tracks"] as Object])]
      default: throw PlayerIssue("Unexpected extra request")
      }
      return try response(request, .openAI, blocks)
    }
    let selection = try await director.select(catalog: catalog, instructions: ["Keep going"], notes: "Set",
      history: ["a"], current: a, excluded: ["a"], clipSeconds: 12,
      dj: DJTurn(messages: [], playing: true, canSchedule: true))
    #expect(selection.ids == ["b"] && !selection.replyOnly && selection.reason.isEmpty)
    #expect(selection.followUp?.seconds == 65 && selection.connectionNotes?.count == 1)
    #expect(selection.notes == "Set" && selection.introductions.isEmpty)
    let memory = try MusicMemory(db)
    #expect(try memory.count() == 2)
    #expect(try memory.guidance()?.analysis == "Check ambient next")
    #expect(try memory.analysisReview()?.nextAnalysis == "Review piano intros")
  }

  @Test @MainActor func scheduledWorkCanScheduleAgainButCannotSkip() async throws {
    var director = Director(provider: .openAI, model: "fixture", key:"test", web:false)
    let visit: Object = ["seconds":60,"purpose":"Continue"]
    let budget = DJResearchBudget()
    let followUp = try #require(DJTurn.FollowUp(visit))
    budget.propose(followUp)
    let question = try #require(budget.question)
    budget.approve(1, for: question.id)
    director.transport = { request in
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let tools = try Director.json(body["tools"]!)
      #expect(tools.contains("check_back") && !tools.contains("\"transport\""))
      let args: Object = ["check_back":visit,"transport":"skip"]
      return try response(request, .openAI, [["type":"function_call","name":"reply","call_id":"c",
        "arguments":try Director.json(args)]])
    }
    let choice = try await director.select(catalog: Catalog([]), instructions: [], notes: "", history: [],
      current: nil, excluded: [], listenerTurn: false,
      dj: DJTurn(messages: [], playing: true, followUp: followUp, canSchedule: true, research: budget))
    #expect(choice.replyOnly && choice.transport == nil && choice.followUp == followUp && choice.reason.isEmpty)
    #expect(budget.remaining == 0 && budget.used == 1)
  }

  @Test @MainActor func seekAndVolumeReachBothEndsAtAnyWidth() {
    for width: CGFloat in [64, 100, 358, 632] {
      #expect(RadioSlider.fraction(at: -20, width: width) == 0)
      #expect(RadioSlider.fraction(at: 5, width: width) == 0)
      #expect(RadioSlider.fraction(at: width / 2, width: width) == 0.5)
      #expect(RadioSlider.fraction(at: width - 5, width: width) == 1)
      #expect(RadioSlider.fraction(at: width + 20, width: width) == 1)
    }
  }

  @Test @MainActor func singleWindowFitsAtCompactAndRegularWidths() async throws {
    _ = NSApplication.shared
    let id = "chat-layout-" + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: id))
    defer { prefs.removePersistentDomain(forName: id) }
    prefs.set(true, forKey:"folderMode")
    prefs.set(try Director.json(["lines":[], "notes":"", "history":[],
      "setPlan":"Keep the shuffle from Late Night. Try a more open bass line before heading towards deeper Detroit records."] as Object)
      .data(using: .utf8), forKey: "station")
    let output = Output()
    let station = Station(defaults: prefs, output: output)
    output.onChange = nil
    let host = NSHostingController(rootView: StationView(station: station, windows: RadioWindows()))
    host.sizingOptions = []
    let window = NSWindow(contentViewController: host)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let song = Song(id:"a", title:"Late Night (Original Mix)", artist:"Artist One", url:URL(fileURLWithPath:#filePath))
    let next = Song(id:"b", title:"Early Morning", artist:"Artist Two", url:URL(fileURLWithPath:#filePath))
    try await Task.sleep(for: .milliseconds(90))
    station.catalog = Catalog([song,next])
    station.lines = [.init(listener:true,text:"Play Detroit techno with some swing."),
                     .init(listener:false,text:"Starting with **Late Night**. Listen for the shuffle in the hi-hats."),
                     .init(listener:true,text:"What made you pick this one?"),
                     .init(listener:false,text:"It leaves the drums a lot of space. The bass comes in late, just as the chords drop away.")]
    station.audio = OutputState(head: Playhead(playID: UUID(), song:song, position:122, duration:300,bpm:128),
                                upcoming:[next], playing:true, mixPoints:.ready(exit:233,entry:18,bars:16))
    station.mixPoints = true
    let followUp = try #require(DJTurn.FollowUp(["seconds": 12, "purpose": "Look for older techno with the same swing.", "suggested_requests": 6] as Object))
    let sink = station.work.begin(.listener, purpose: "Play Detroit techno with some swing.") { _ in }
    sink(DirectorMessage(1,"DJ","search_library","genre = Techno"))
    station.work.finish(Selection(ids:["a","b"], reason:"", notes:"", sources:[],
      activity:"Late Night leaves room for the bass line on Early Morning."), queued: [song,next])
    station.researchBudget.propose(followUp)
    func tickers(in view: NSView) -> [ChannelTitleTickerView] {
      if let ticker = view as? ChannelTitleTickerView { return [ticker] }
      return view.subviews.flatMap { tickers(in: $0) }
    }
    let rightEdge = window.frame.maxX
    for width in [820, 490, 650, 539, 540, 491, 1000, 790] {
      if width == 650 {
        let q = try #require(station.researchBudget.question)
        station.researchBudget.approve(30, for: q.id)
        try station.researchBudget.debit()
        let visit = station.work.begin(.research, purpose: followUp.purpose) { _ in }
        var sample = DescriptionUsage(director: Director(provider:.openAI, model:"gpt-6.3-astra", key:"test", web:false),
          response:["usage":["input_tokens":12500,"output_tokens":270]], tracks:4)
        sample.includeClips(seconds: 12)
        visit(DirectorMessage(1,RadioIdentity.title,"Usage", "", usage: sample))
        visit(DirectorMessage(1,"DJ","listen","Early Morning · 12s at 22s"))
        visit(.result(1, tool:"save_note", value:"", object:["saved":"Early Morning · delayed bass"]))
        station.work.finish(Selection(ids:[], reason:"", notes:"", sources:[],
          activity:"The bass on Early Morning comes in after the chords. That gives the outgoing drums another eight bars."))
        station.work.nextDate = Date().addingTimeInterval(60)
        station.model = "A custom model with a very long name and a release date"
        var long = song
        long.title = "Late Night (The Detroit Sessions Extended Instrumental Version)"
        long.artist = "Artist One featuring Artist Two & Friends"
        var upcoming = next
        upcoming.title = "Early Morning (Warehouse Rework with a very long title)"
        station.audio = OutputState(head: Playhead(playID: UUID(), song:long, position:122, duration:300,bpm:128),
                                    upcoming:[upcoming], playing:true, mixPoints:.ready(exit:233,entry:18,bars:16))
      }
      if width == 790 {
        station.model = "gpt-6.3-astra"
        station.audio = OutputState(head: Playhead(playID: UUID(), song:song, position:122, duration:300,bpm:128),
                                    upcoming:[next], playing:true, mixPoints:.ready(exit:233,entry:18,bars:16))
      }
      window.appearance = NSAppearance(named: [490,650,1000,790].contains(width) ? .darkAqua : .aqua)
      window.setContentSize(NSSize(width:width, height:width < 500 ? 470 : 740))
      window.setFrameOrigin(NSPoint(x:rightEdge - CGFloat(width), y:window.frame.minY))
      try await Task.sleep(for: .milliseconds(120))
      let view = host.view
      view.layoutSubtreeIfNeeded()
      #expect(station.audio.head.song?.id == "a")
      #expect(view.bounds.width == CGFloat(width))
      #expect(view.fittingSize.width <= CGFloat(width))
      let labels = tickers(in: view)
      #expect(labels.count == 3)
      for label in labels {
        #expect(view.bounds.contains(label.convert(label.bounds, to: view)))
        #expect(label.bounds.width > 40)
      }
      let title = try #require(labels.first { $0.accessibilityLabel()?.hasPrefix("Late Night") == true })
      let upcoming = try #require(labels.first { $0.accessibilityLabel()?.hasPrefix("Early Morning") == true })
      #expect(title.bounds.width >= 190)
      #expect(upcoming.bounds.width >= 180)
      #expect(!title.convert(title.bounds, to: view).intersects(upcoming.convert(upcoming.bounds, to: view)))
      if width == 790 { #expect(station.work.history.first?.metrics.contains("12s audio") == true) }
      try savePreview(view, name: String(width))
    }

    var untitledArtist = song
    untitledArtist.artist = ""
    station.audio = OutputState(head: Playhead(playID: UUID(), song: untitledArtist, position: 296,
      duration: 300, mix: "Fade", incoming: next), playing: true)
    window.setContentSize(NSSize(width: 490, height: 510))
    try await Task.sleep(for: .milliseconds(90))
    host.view.layoutSubtreeIfNeeded()
    #expect(tickers(in: host.view).count == 2)
    try savePreview(host.view, name: "mix")

    if ProcessInfo.processInfo.environment["RADIO_RENDER_TEST"] == "1" {
      station.audio = OutputState()
      station.lines = []
      station.applyModel(provider: .openAI, access: .apiKey, profile: "", model: "gpt-6.3-astra",
                         key: "fixture", remember: false)
      try await Task.sleep(for: .milliseconds(120))
      try savePreview(host.view, name: "empty")
      let feed = station.conversations.playback.begin(model: "DJ")
      feed(DirectorMessage(1, "DJ", "search_library", "Detroit techno with some swing", data: "{}"))
      feed(DirectorMessage(1, RadioIdentity.title, "search_library", "Late Night · Artist One"))
      station.conversations.playback.end("Ready")
      let activity = NSHostingController(rootView: DirectorConversationView(conversations: station.conversations))
      activity.sizingOptions = []
      let log = NSWindow(contentViewController: activity)
      log.isReleasedWhenClosed = false
      defer { log.close() }
      log.setContentSize(NSSize(width: 450, height: 315))
      try await Task.sleep(for: .milliseconds(90))
      try savePreview(activity.view, name: "activity")

      let settings = RadioSettingsWindow()
      let preview = NSHostingController(rootView: Preferences(station: station, settingsWindow: settings)
        .defaultAppStorage(prefs))
      preview.sizingOptions = []
      let panel = NSWindow(contentViewController: preview)
      panel.isReleasedWhenClosed = false
      defer { panel.close() }
      for pane in SettingsPane.allCases {
        settings.pane = pane
        panel.appearance = NSAppearance(named: pane == .model ? .darkAqua : .aqua)
        for width in [710, 510] {
          panel.setContentSize(NSSize(width: width, height: width == 510 ? 380 : 480))
          try await Task.sleep(for: .milliseconds(90))
          try savePreview(preview.view, name: "\(pane)-\(width)")
        }
      }
    }
  }

  @Test @MainActor func detailedActivityScrollsWithMoreThanOnePageAndAnIncomingResult() async throws {
    _ = NSApplication.shared
    let log = DirectorConversations()
    let send = log.playback.begin(model: "DJ")
    for i in 1...65 {
      send(DirectorMessage(i, "DJ", "search_library", "Search \(i) " + String(repeating: "artist, ", count: 42)))
    }
    let host = NSHostingController(rootView: DirectorConversationView(conversations: log))
    host.sizingOptions = []
    let window = NSWindow(contentViewController: host)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.setContentSize(NSSize(width: 450, height: 315))
    try await Task.sleep(for: .milliseconds(120))
    host.view.layoutSubtreeIfNeeded()
    func scrollView(_ view: NSView) -> NSScrollView? {
      if let scroll = view as? NSScrollView { return scroll }
      for child in view.subviews { if let found = scrollView(child) { return found } }
      return nil
    }
    let scroll = try #require(scrollView(host.view))
    let document = try #require(scroll.documentView)
    #expect(document.bounds.height > scroll.contentSize.height * 2)
    for y in [0, document.bounds.height, 0, document.bounds.height] {
      scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
      scroll.reflectScrolledClipView(scroll.contentView)
      host.view.layoutSubtreeIfNeeded()
    }
    send(DirectorMessage(66, "DJ", "inspect_tracks", "Next record"))
    try await Task.sleep(for: .milliseconds(100))
    #expect(log.playback.entries.count == 66)
    #expect(scroll.documentVisibleRect.maxY >= document.bounds.maxY - 2)
  }

  @MainActor private func savePreview(_ view: NSView, name: String) throws {
    guard ProcessInfo.processInfo.environment["RADIO_RENDER_TEST"] == "1" else { return }
    view.layoutSubtreeIfNeeded()
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?
      .write(to: URL(fileURLWithPath: "/tmp/radio-layout-\(name).png"))
  }
}
