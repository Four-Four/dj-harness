import Foundation
import Testing
@testable import FourFourRadio

struct RadioMaterialTests {
  private func song(_ title: String, genre: String = "House", duration: Double = 300) -> Song {
    Song(id: title, title: title, artist: "Resident", genre: genre, duration: duration,
         url: URL(fileURLWithPath: #filePath))
  }

  @Test func identifyTheVersionIndependentlyOfItsAlbumAndPlaylist() {
    let vocals = ["Acapella", "A Cappella", "Acappella", "Accapella", "Acapella Mix",
                  "Vocals Only", "Isolated Vocal", "ACCAPPELLA", "Toolapella"]
      .map { song("Baby Can You Reach (\($0))") }
    var full = song("Baby Can You Reach (Original Acetate)")
    full.playlists = ["Acapellas"]
    full.album = "House Legacy (Acapella Edition)"
    var file = song("Lose Your Love")
    file.url = URL(fileURLWithPath: "/fixture/track_ACAPELLA-126bpm.aiff")
    var tagged = song("Gospel")
    tagged.myTags = ["DJ Tools"]
    let other = [song("Sun Is Shining", genre: "DJ Tools / Acapellas"), song("Beat (DJ Tool)"),
                 song("Untitled", genre: "Loop Samples"), song("Some Beat (Drum Tool)"),
                 song("Recording (Vocal Stem)"), song("Kit_120_Drum_Loop", duration: 16), tagged, file]
    let complete = [full, song("Sweet Dreams (Vocal Mix)"), song("The Loop (Extended Mix)"),
                    song("One Shot Hyper (Original Mix)"), song("A Little Something", duration: 40),
                    song("Warehouse Tool (Original Mix)"), song("Club (Instrumental Mix)")]
    let library = Catalog(vocals + other + complete)
    #expect(library.material.count == vocals.count + other.count)
    #expect(complete.allSatisfy { library.material[$0.id] == nil })
    #expect(vocals.allSatisfy { library.material[$0.id] == .acapella })
    #expect(library.search(["query": "baby can you reach"], excluding: []).count == vocals.count + 1)
    #expect(library.rankedPage(["query": "baby can you reach"], excluding: []).rows.map(\.id) == [full.id])
    #expect(library.rankedPage([:], excluding: []).total == complete.count)
    #expect(library.browse(["field": "title"], excluding: [])["distinct_values"] as? Int == complete.count)
    #expect(library.rankedPage(["genre": "DJ Tools"], excluding: []).rows.isEmpty)
  }

  @Test func radioIgnoresComponentsEvenWithStrongAudioAndNotebookLinks() throws {
    let seed = song("First"), target = song("Full track"), stem = song("My vocal stem")
    let isolated = song("Baby Can You Reach (Acapella)")
    let tool = song("Turn", duration: 27)
    let records = [seed, target, stem, isolated, tool]
    var lib = Catalog(records)
    var profiles = [String: RecordingProfile]()
    for item in records {
      var p = try #require(RecordingProfile(item))
      let tags = item.id == tool.id || item.id == target.id ? ["club tool"] : ["soulful vocals"]
      p.interpretation = .init(character: "Warm", tags: tags, next: ["soulful vocals"], basis: "inferred", model: "test")
      p.excerpts = [["rms_dbfs": -12, "low_band_power_fraction_180hz": 0.65,
        "level_rises_per_second": 3, "level_spread_db_p90_p10": 9]]
      profiles[item.id] = p
    }
    lib.graph = try MusicGraph(catalog: lib, profiles: profiles)
    lib.graph.apply([MusicNote(key: "pair", text: "Play this next", source: "test", tags: ["play-next"],
                               trackIDs: [seed.id, isolated.id])])
    #expect(lib.material[tool.id] == .tool && lib.material[target.id] == nil)
    #expect(lib.graph.vocabulary.matches("soulful vocals").map(\.index) == [0])
    for route in MusicGraph.Route.allCases {
      let list = lib.graph.connections(from: seed.id, in: lib, excluding: [], route: route)
      #expect(list.allSatisfy { $0.id == target.id })
    }
    let next = lib.graph.continuation(from: seed.id, in: lib, route: .explore, history: [target.id],
                                      excluded: [], count: 4)
    #expect(next.map(\.id) == [target.id])
    #expect(lib.graph.continuation(from: seed.id, in: lib, route: .explore, history: [],
                                   excluded: [target.id], count: 4).isEmpty)
  }

  @Test func describeSkipsComponentsBeforeSendingABatch() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let full = song("Song")
    var lib = Catalog([song("Isolated Vocals"), song("DJ Tool"), song("Bass Stem"), full],
                      memoryURL: dir.appendingPathComponent("library.sqlite"))
    lib.graph = try ConnectionAnalysis.load(lib)
    #expect(lib.graph.pendingDescriptions == 1)
    var director = Director(provider: .openAI, model: "test", key: "test", web: false)
    var calls = 0
    director.transport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let data = try #require((body["input"] as? [Object])?.first?["content"] as? String)
      let tracks = try #require(try JSONSerialization.jsonObject(with: Data(data.utf8)) as? [Object])
      #expect(tracks.compactMap { $0["id"] as? String } == [full.id])
      let json = #"[{"id":"Song","basis":"inferred","tags":[],"next":[],"character":"Warm"}]"#
      let block: Object = ["type": "output_text", "text": json]
      let reply: Object = ["output": [["type": "message", "content": [block]] as Object]]
      return (try JSONSerialization.data(withJSONObject: reply),
              HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let first = try await ConnectionAnalysis.run(lib, director: director, limit: 100) { _ in }
    #expect(first.saved == 1 && first.total == 1 && first.usage.last?.tracks == 1)
    lib.graph = try ConnectionAnalysis.load(lib)
    #expect(lib.graph.pendingDescriptions == 0)
    let second = try await ConnectionAnalysis.run(lib, director: director, limit: 100) { _ in }
    #expect(second.total == 0 && calls == 1)
  }

  @Test(arguments: ["play the acapella", "play some house", "play house without acapellas", "refill"])
  func requestIsLimitedToTheCurrentListenerTurn(command: String) async throws {
    let vocal = song("Sun Is Shining (Acapella)"), full = song("Sun Is Shining (De Luxe Edit)")
    let library = Catalog([vocal, full])
    let explicit = command == "play the acapella"
    var director = Director(provider: .openAI, model: "test", key: "test", web: false)
    var calls = 0
    director.transport = { request in
      calls += 1
      let args: Object = calls == 1 ? ["query": "sun is shining"] :
        ["ids": [calls == 2 ? vocal.id : full.id], "reason": "Selected", "notebook": ""]
      let item: Object = ["type": "function_call", "call_id": "call-\(calls)",
        "name": calls == 1 ? "search_library" : "choose_tracks", "arguments": try Director.json(args)]
      return (try JSONSerialization.data(withJSONObject: ["output": [item]]),
              HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let picked = try await director.select(catalog: library,
      instructions: ["play the acapella", command == "refill" ? "play the acapella" : command],
      notes: "Try the acapella", history: [], current: nil, excluded: [], queued: [vocal],
      listenerTurn: command != "refill")
    #expect(picked.ids == [explicit ? vocal.id : full.id])
    #expect(calls == (explicit ? 2 : 3))
  }
}
