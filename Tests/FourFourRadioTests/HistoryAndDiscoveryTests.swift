import AVFoundation
import AppKit
import Combine
import Testing

@testable import FourFourRadio

struct HistoryAndDiscoveryTests {
  @Test @MainActor func shortScansLeaveAnAccurateResultAfterTheProgressBarCloses() async throws {
    let suite = "radio-scan-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.set(true, forKey: "folderMode")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: folder)
    }
    let session = RadioAppSession(defaults: defaults)
    let station = session.station
    var sceneChanges = 0
    let changes = session.objectWillChange.sink { sceneChanges += 1 }
    defer { changes.cancel() }
    // Playback, catalogue import and conversation updates must stay inside
    // their views. Only menu insertion and removal can change the app scene.
    for i in 0..<100 {
      station.audio.head.position = Double(i)
      station.libraryStatus = "Opening \(i)"
    }
    station.conversations.playback.clear()
    station.dismissConnectionMenu()
    #expect(sceneChanges == 0 && !session.menuVisible)
    let delegate = AppDelegate()
    delegate.station = station
    let app = NSApplication.shared
    station.runConnectionsInBackground()
    #expect(!station.showConnectionMenu)
    #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
    pcm.frameLength = pcm.frameCapacity
    var tracks = [Song]()
    for i in 0..<10 {
      let url = folder.appendingPathComponent("track-\(i).wav")
      let file = try AVAudioFile(forWriting: url, settings: format.settings)
      try file.write(from: pcm)
      tracks.append(Song(id: String(i), title: "Track \(i)", url: url))
    }
    let missing = Song(id: "missing", title: "Missing audio", url: folder.appendingPathComponent("absent.wav"))
    func scan(_ songs: [Song]) async throws -> ConnectionAnalysis.Report {
      var catalog = Catalog(songs, memoryURL: folder.appendingPathComponent("profiles.sqlite"))
      catalog.graph = try ConnectionAnalysis.load(catalog)
      station.dismissConnectionMenu()
      let before = sceneChanges
      station.catalog = catalog
      station.buildConnections(usingModel: false, limit: 10)
      #expect(!station.showConnectionMenu)
      station.runConnectionsInBackground()
      #expect(session.menuVisible && sceneChanges == before + 1)
      #expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(app))
      station.dismissConnectionMenu()
      #expect(station.connectionProgress != nil)
      #expect(!session.menuVisible && sceneChanges == before + 2)
      #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
      station.runConnectionsInBackground()
      let deadline = ContinuousClock.now + .seconds(5)
      while station.connectionProgress != nil, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      try #require(station.connectionProgress == nil)
      #expect(!station.connectionInBackground && station.showConnectionMenu)
      #expect(session.menuVisible && sceneChanges == before + 3)
      #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
      return try #require(station.connectionReport)
    }
    let saved = try await scan(tracks)
    #expect(!saved.warning && saved.message.contains("10 saved"))
    #expect(station.catalog.graph.sampled == 10)
    let repeatPass = try await scan(tracks)
    #expect(repeatPass.message == "All tracks already sampled")
    let failed = try await scan([missing])
    #expect(failed.warning && failed.message.contains("0 saved") && failed.message.contains(missing.title))
    let extra = Song(id: "extra", title: "Extra", url: tracks[0].url)
    let partial = try await scan([extra, missing])
    #expect(partial.warning && partial.message.contains("1 saved") && partial.message.contains("1 skipped"))
    station.buildConnections(usingModel: false, limit: 10)
    station.runConnectionsInBackground()
    station.stopConnections()
    station.refresh()
    #expect(station.connectionProgress == nil && !station.showConnectionMenu)
    #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
  }

  @Test @MainActor func lastHeardTrackReopensPausedAndKeepsItsPlace() async throws {
    let suite = "radio-relaunch-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: folder)
    }
    defaults.set(true, forKey: "folderMode")
    defaults.set(folder.path, forKey: "musicFolder")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    do {
      let file = try AVAudioFile(forWriting: folder.appendingPathComponent("Last record.wav"), settings: format.settings)
      let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
      pcm.frameLength = pcm.frameCapacity
      for _ in 0..<4 { try file.write(from: pcm) }
    }
    func waitFor(_ condition: () -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(5)
      while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
      try #require(condition())
    }
    let output = Output()
    let original = Station(defaults: defaults, output: output)
    try await waitFor { !original.indexing }
    let song = try #require(original.catalog.songs.first)
    let play = UUID()
    // Build 25 stored confirmed plays and their intros without a transport position.
    var heard = song
    heard.djNote = DJNote(lineup: .fixture(), text: "I like that opening line.", selectionReason: "")
    output.onPlayed?(play, heard, Date())
    let reopened = Station(defaults: defaults)
    try await waitFor { reopened.audio.head.playID == play }
    #expect(!reopened.audio.playing && reopened.audio.head.position == 0)
    #expect(reopened.introduction?.text == heard.djNote?.text)
    #expect(reopened.history.map(\.id) == [play] && reopened.audio.upcoming.isEmpty)
    reopened.seek(1.75, trackID: song.id)
    try await waitFor { reopened.history.last?.resumePosition == 1.75 }
    var requests = 0
    let resumed = Station(defaults: defaults, directorFactory: {
      requests += 1
      throw PlayerIssue("Fixture director")
    })
    try await waitFor { resumed.audio.head.playID == play }
    #expect(resumed.audio.head.song?.id == song.id && resumed.audio.head.position == 1.75)
    #expect(!resumed.audio.playing && resumed.history.count == 1)
    #expect(resumed.introduction?.lineup == .fixture())
    resumed.refreshIntroduction()
    #expect(requests == 0)
    resumed.audio.playing = true
    resumed.refreshIntroduction()
    #expect(requests == 0 && resumed.introduction?.text == heard.djNote?.text)

    resumed.resetSession()
    let cleared = Station(defaults: defaults)
    try await waitFor { !cleared.indexing }
    #expect(cleared.audio.head.song == nil && cleared.history.isEmpty)
    var missing = song
    missing.title = "Another track with the same library ID"
    output.onPlayed?(UUID(), missing, Date())
    let unavailable = Station(defaults: defaults)
    try await waitFor { !unavailable.indexing }
    #expect(unavailable.audio.head.song == nil && unavailable.audio.upcoming.isEmpty)
  }

  @Test func olderPlaysAndRepeatedTracksSurviveRelaunch() throws {
    let decoder = JSONDecoder()
    let old = try decoder.decode([PlayedTrack].self, from: Data(#"["a","b","a"]"#.utf8))
    #expect(old.map(\.trackID) == ["a", "b", "a"])
    #expect(Set(old.map(\.id)).count == 3 && old.allSatisfy { $0.playedAt == nil })
    let song = Song(id: "a", title: "Red Clay", artist: "Freddie Hubbard",
                    url: URL(fileURLWithPath: "/fixture/a"))
    #expect(old[0].libraryTrack(in: Catalog([song]))?.title == song.title)
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let plays = old + [PlayedTrack(song, at: now, id: UUID())]
    let restored = try decoder.decode([PlayedTrack].self, from: JSONEncoder().encode(plays))
    #expect(restored.map(\.id) == plays.map(\.id))
    let last = try #require(restored.last)
    #expect(last.playedAt == now && last.title == song.title && last.artist == song.artist)
    #expect(last.introduction == nil && old.allSatisfy { $0.introduction == nil })
    #expect(last.libraryTrack(in: Catalog([])) == nil)
    var other = song
    other.title = "Same ID in another library"
    #expect(last.libraryTrack(in: Catalog([other])) == nil)
  }

  @Test @MainActor func quittingDuringABlendRemembersTheLatestAudibleDeck() throws {
    let suite = "radio-blend-relaunch-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "folderMode")
    let output = Output()
    let station = Station(defaults: defaults, output: output)
    var outgoing = Song(id: "a", title: "Outgoing", url: URL(fileURLWithPath: "/fixture/a"))
    outgoing.djNote = DJNote(lineup: .fixture(), text: "Listen to the keys.", selectionReason: "")
    let incoming = Song(id: "b", title: "Incoming", url: URL(fileURLWithPath: "/fixture/b"))
    let first = UUID(), second = UUID()
    output.onPlayed?(first, outgoing, Date())
    var head = Playhead(playID: first, song: outgoing, position: 188, duration: 220, incoming: incoming)
    output.onChange?(.init(head: head, playing: true))
    station.savePlaybackPosition()
    #expect(station.history.last?.trackID == outgoing.id && station.history.last?.resumePosition == 188)

    head.incomingPosition = 35.75
    output.onPlayed?(second, incoming, Date())
    output.onChange?(.init(head: head, playing: true))
    station.savePlaybackPosition()
    let restored = Station(defaults: defaults).history
    #expect(restored.last?.id == second && restored.last?.resumePosition == 35.75)
  }

  @Test @MainActor func introductionsFollowConfirmedPlaysAcrossBlendsAndRelaunch() throws {
    let suite = "radio-history-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "folderMode")
    let output = Output()
    let station = Station(defaults: defaults, output: output)
    let song = Song(id: "a", title: "Red Clay", artist: "Freddie Hubbard",
                    url: URL(fileURLWithPath: "/fixture/a"))
    let first = UUID(), repeatPlay = UUID(), incoming = UUID()
    let now = Date()
    var announced = song
    let firstLine = "I wanted you to hear that opening bass figure."
    announced.djNote = DJNote(lineup: .fixture(), text: firstLine, selectionReason: "")
    output.onChange?(.init(head: .init(playID: first, song: announced)))
    #expect(station.history.isEmpty)
    output.onPlayed?(first, song, now)
    #expect(station.history.first?.introduction?.text == firstLine)

    // The next performance of the same recording reaches the output before its note is ready.
    output.onPlayed?(repeatPlay, song, now.addingTimeInterval(100))
    #expect(station.history.last?.introduction == nil)
    let secondLine = "This time I want to stay with the trumpet."
    announced.djNote = DJNote(lineup: .fixture(), text: secondLine, selectionReason: "")
    output.onChange?(.init(head: .init(playID: repeatPlay, song: announced)))
    #expect(station.history.map { $0.introduction?.text } == [firstLine, secondLine])

    var next = Song(id: "b", title: "Next record", url: URL(fileURLWithPath: "/fixture/b"))
    let blendLine = "I kept this one for the handover."
    next.djNote = DJNote(lineup: .fixture(), text: blendLine, selectionReason: "")
    output.onPlayed?(incoming, next, now.addingTimeInterval(200))
    #expect(station.history.last?.introduction?.text == blendLine)

    let replacement = "I could listen to that horn all night."
    announced.djNote = DJNote(lineup: .fixture("John Peel"), text: replacement, selectionReason: "")
    output.onChange?(.init(head: .init(playID: repeatPlay, song: announced)))
    station.refreshIntroduction(force: true)
    let restored = Station(defaults: defaults).history
    #expect(restored.map(\.id) == [first, repeatPlay, incoming])
    #expect(restored.map { $0.introduction?.text } == [firstLine, replacement, blendLine])
    #expect(restored.map { $0.introduction?.presenter } == ["Sam Divine", "John Peel", "Sam Divine"])
  }

  @Test(arguments: [Provider.openAI, .anthropic], ["verified", "uncited", "disabled", "webOff"])
  func offersOnlyCitedBeatportTracks(provider: Provider, mode: String) async throws {
    let page = "https://www.beatport.com/track/example/123"
    let local = Song(id: "local", title: "Local choice", url: URL(fileURLWithPath: "/fixture/a"))
    let enabled = mode != "disabled" && mode != "webOff"
    var director = Director(provider: provider, model: "fixture", key: "test",
                            web: mode != "webOff", beatportDiscovery: mode != "disabled")
    var round = 0
    director.transport = { request in
      round += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let tools = try #require(body["tools"] as? [Object])
      let choosing = round == 2
      if choosing {
        let choose = try #require(tools.first { $0["name"] as? String == "choose_tracks" })
        let schema = try #require((choose["parameters"] ?? choose["input_schema"]) as? Object)
        let fields = try #require(schema["properties"] as? Object)
        #expect((fields["beatport_url"] != nil) == enabled)
      }
      let args: Object = choosing
        ? ["ids": [local.id], "reason": "A local alternative", "notebook": "", "beatport_url": page]
        : ["query": "missing exact mix"]
      let name = choosing ? "choose_tracks" : "search_library"
      let cited = (mode == "uncited" ? page + "4" : page) + "?utm_source=test"
      var blocks: [Object] = []
      if provider == .openAI {
        blocks.append(["type": "function_call", "call_id": "call-\(round)", "name": name,
                       "arguments": try Director.json(args)])
        if choosing {
          blocks.append(["type": "web_search_call", "action": ["sources": [["url": cited]]]])
        }
      } else {
        if choosing {
          blocks.append(["type": "web_search_tool_result", "content": [
            ["type": "web_search_result", "url": cited]]])
        }
        blocks.append(["type": "tool_use", "id": "call-\(round)", "name": name, "input": args])
      }
      return (try JSONSerialization.data(withJSONObject: [
        provider == .openAI ? "output" : "content": blocks]),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let pick = try await director.select(catalog: Catalog([local]), instructions: ["Try this mix"],
      notes: "", history: [], current: nil, excluded: [], queued: [local])
    #expect(pick.ids == [local.id])
    #expect(pick.beatportTrack?.absoluteString == (mode == "verified" ? page : nil))
    #expect(round == 2)
  }

  @Test func exactRequestCanEndWithJustABrowserLink() async throws {
    let page = "https://www.beatport.com/track/missing-mix/321"
    var director = Director(provider: .openAI, model: "fixture", key: "test", web: true,
                            beatportDiscovery: true)
    var round = 0
    director.transport = { request in
      round += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let tools = try #require(body["tools"] as? [Object])
      let block: Object
      switch round {
      case 1:
        block = ["type": "function_call", "call_id": "local", "name": "search_library",
                 "arguments": try Director.json(["query": "Missing mix"])]
      case 2:
        #expect(tools.contains { $0["type"] as? String == "web_search" })
        block = ["type": "web_search_call", "action": ["sources": [["url": page]]]]
      default:
        #expect(tools.contains { $0["name"] as? String == "choose_tracks" })
        block = ["type": "function_call", "call_id": "result", "name": "choose_tracks",
                 "arguments": try Director.json(["ids": [], "reason": "Available on Beatport",
                                                 "notebook": "", "beatport_url": page])]
      }
      return (try JSONSerialization.data(withJSONObject: ["output": [block]]),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let pick = try await director.select(catalog: Catalog([]), instructions: ["Play the missing mix"],
      notes: "", history: [], current: nil, excluded: [])
    #expect(pick.ids.isEmpty && pick.beatportTrack?.absoluteString == page && round == 3)
  }

  @Test func beatportLinksMustIdentifyAnOfficialTrack() throws {
    let bad = ["https://beatport.com.example/track/test/1", "http://beatport.com/track/test/1",
               "https://example@beatport.com/track/test/1", "https://beatport.com/release/test/1",
               "https://beatport.com/track/test/missing"]
    for raw in bad {
      #expect(Director.beatportTrackPage(try #require(URL(string: raw))) == nil)
    }
    let localized = URL(string: "https://www.beatport.com/de/track/example/12?ref=example#play")!
    #expect(Director.beatportTrackPage(localized)?.absoluteString == "https://www.beatport.com/de/track/example/12")
  }
}
