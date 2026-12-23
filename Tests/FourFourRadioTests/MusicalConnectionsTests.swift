import Foundation
import Testing
@testable import FourFourRadio

struct MusicalConnectionsTests {
  @Test func vocabularyPreservesBoundaries() throws {
    let compound = MusicalVocabulary.terms("Breaks / Breakbeat / UK Bass")
    #expect(compound.contains("breakbeat"))
    #expect(compound.contains("uk bass"))
    #expect(!compound.contains("bass"))
    #expect(MusicalVocabulary.terms("Organic House / Downtempo").contains("organic house"))
    #expect(MusicalVocabulary.terms("Funky / Groove / Jackin’ House").contains("jackin house"))
    #expect(MusicalVocabulary.terms("dance-breakbeat / drum & bass-jungle").contains("breakbeat"))
    let techno = MusicalVocabulary.terms("Techno (Raw / Deep / Hypnotic)")
    #expect(techno.contains("hypnotic techno"))
    #expect(!techno.contains("hypnotic"))
    #expect(!techno.contains("raw drums"))
    #expect(!techno.contains("dub techno"))
    #expect(!MusicalVocabulary.terms("Deep House").contains("house"))
    #expect(!MusicalVocabulary.terms("Electro House").contains("electro"))
    #expect(!MusicalVocabulary.terms("Psy-Trance").contains("trance"))
    #expect(!MusicalVocabulary.terms("Dubstep").contains("dub"))
    #expect(MusicalVocabulary.terms("Drum & Bass") == MusicalVocabulary.terms("D’n’B"))
  }

  @Test func directionIsIndexedOnceAcrossGenresTagsAndDescriptions() throws {
    let path = URL(fileURLWithPath: #filePath)
    let seed = Song(id: "a", title: "First", genre: "Trance", url: path)
    let direct = Song(id: "b", title: "Second", genre: "Breaks", myTags: ["breakbeat"], url: path)
    let composite = Song(id: "c", title: "Third", genre: "Breaks / Breakbeat / UK Bass", url: path)
    let unrelated = Song(id: "d", title: "Breakbeat", genre: "Bass House", url: path)
    let tagged = Song(id: "e", title: "Fifth", genre: "Electronic", myTags: ["Jungle / D&B"], url: path)
    let lib = Catalog([seed, direct, composite, unrelated, tagged])
    var origin = try #require(RecordingProfile(seed))
    origin.interpretation = .init(character: "", tags: [], next: ["breakbeat", "breaks", "dnb"],
                                  basis: "inferred", model: "test")
    var target = try #require(RecordingProfile(direct))
    target.interpretation = .init(character: "", tags: ["break beat"], next: [], basis: "inferred", model: "test")
    let graph = try MusicGraph(catalog: lib, profiles: ["a": origin, "b": target])
    let options = graph.connections(from: "a", in: lib, excluding: [], route: .related)
    #expect(Set(options.map(\.id)) == ["b", "c", "e"])
    #expect(options.first(where: { $0.id == "b" })?.reasons == ["Director suggests · breakbeat"])
    #expect(graph.vocabulary.matches("breakbeat").count == 2)
    #expect(graph.vocabulary.matches("breakbeat").filter(\.component).count == 1)
    #expect(!graph.connections(from: "b", in: lib, excluding: [], route: .related).contains { $0.id == "a" })
    #expect(graph.connections(from: "a", in: lib, excluding: ["b", "e"], route: .related).map(\.id) == ["c"])
  }

  private var astra: Director {
    Director(provider: .openAI, model: "gpt-6.3-astra", key: "", web: false, access: .account)
  }

  @Test func legacyReviewsHaveNoInventedTimingsAndStopReasonsSurviveRelaunch() throws {
    let old = DescriptionUsage(director: astra, response: response, tracks: 10)
    let legacy = try JSONDecoder().decode(DescriptionUsage.self, from: JSONEncoder().encode(old))
    #expect(legacy.responseSeconds == nil)
    var progress = ConnectionAnalysis.Progress(processed: 20, total: 31, saved: 20)
    progress.usage.add(legacy)
    #expect(progress.timing == nil)
    var timed = old
    timed.responseSeconds = 25
    progress.usage.add(timed)
    #expect(progress.timing != nil && progress.timing?.contains("left") == false)
    timed.responseSeconds = 35
    progress.usage.add(timed)
    #expect(progress.timing?.contains("30") == true && progress.timing?.contains("left") == true)
    typealias Checkpoint = ConnectionAnalysis.Checkpoint
    let failure = PlanFailure(["code": "subscription_sharing_usage_limit_exceeded", "message": "private"])
    let original = Checkpoint(progress, outcome: Checkpoint.reason(failure))
    let data = try JSONEncoder().encode(original)
    #expect(!String(decoding: data, as: UTF8.self).contains("private"))
    let restored = try JSONDecoder().decode(Checkpoint.self, from: data)
    #expect(restored == original && restored.outcome == .usageLimit)
    let report = ConnectionAnalysis.Report(previous: restored)
    #expect(report.warning && report.message.contains("20 saved"))
    #expect(Checkpoint.reason(URLError(.timedOut)) == .network)
    #expect(Checkpoint.reason(PlayerIssue("invalid", isInvalidDescription: true)) == .rejected)
  }

  @Test func sharedTagsUseOnlyTaggedPopulationAndCannotStackPastDirection() throws {
    let path = URL(fileURLWithPath: #filePath)
    let seed = Song(id: "start", title: "Start", url: path)
    let similar = Song(id: "similar", title: "Similar", url: path)
    let target = Song(id: "target", title: "Contrast", genre: "Breakbeat", url: path)
    let common = ["tech house", "bass heavy", "percussive", "rolling", "playful"]
    var profiles = [String: RecordingProfile]()
    func describe(_ song: Song, tags: [String], next: [String] = []) throws {
      var p = try #require(RecordingProfile(song))
      p.interpretation = .init(character: "", tags: tags, next: next, basis: "inferred", model: "test")
      profiles[song.id] = p
    }
    try describe(seed, tags: common + ["breakbeat"], next: ["breakbeat"])
    try describe(similar, tags: common)
    try describe(target, tags: ["breakbeat"])
    let more = (0..<300).map { Song(id: String($0), title: String($0), url: path) }
    for song in more.prefix(10) { try describe(song, tags: ["tech house", "bass heavy"]) }
    for extras in [10, 300] {
      let lib = Catalog([seed, similar, target] + more.prefix(extras))
      let graph = try MusicGraph(catalog: lib, profiles: profiles)
      for rotation in 0..<12 {
        let list = graph.connections(from: seed.id, in: lib, excluding: [], route: .related, rotation: rotation)
        #expect(list.first?.id == target.id)
        #expect(list.first?.reasons == ["Director suggests · breakbeat"])
        let secondary = try #require(list.first(where: { $0.id == similar.id }))
        #expect(secondary.reasons.count == 2)
        #expect(!secondary.reasons.contains("character · tech house"))
        #expect(!secondary.reasons.contains("character · bass heavy"))
      }
    }
  }

  @Test func reasoningEffortIsScopedToDescribe() async throws {
    #expect(DescriptionEffort.choices(provider: .openAI, model: astra.model) == DescriptionEffort.allCases)
    #expect(DescriptionEffort.choices(provider: .anthropic, model: "claude-sonnet-5-5") == [.automatic])
    #expect(DescriptionEffort.choices(provider: .openAI, model: "unknown") == [.automatic])
    for effort in DescriptionEffort.allCases {
      var director = astra
      director.access = .apiKey
      director.descriptionEffort = effort
      var calls = 0
      director.transport = { request in
        calls += 1
        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
        if calls == 1 && effort != .automatic {
          #expect((body["reasoning"] as? Object)?["effort"] as? String == effort.rawValue)
        } else {
          #expect(body["reasoning"] == nil)
        }
        let json = #"[{"id":"one","basis":"inferred","tags":[],"next":[],"character":"Warm"}]"#
        let block: Object = ["type": "output_text", "text": json]
        let reply: Object = ["output": [["type": "message", "content": [block]] as Object]]
        return (try JSONSerialization.data(withJSONObject: reply),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
      }
      let song = Song(id: "one", title: "One", url: URL(fileURLWithPath: #filePath))
      let rows = try await director.describeRecordings([song], in: Catalog([song])) { usage in
        #expect(usage.requestedEffort == effort)
      }
      #expect(rows["one"]?.requestedEffort == effort)
      _ = try await director.recordingResponse(prompt: "Describe", input: "One")
      #expect(calls == 2)
    }
  }
  private var response: Object {
    ["model": "gpt-6.3-astra", "usage": [
      "input_tokens": 5000, "input_tokens_details": ["cached_tokens": 1000, "cache_write_tokens": 2000],
      "output_tokens": 1500, "output_tokens_details": ["reasoning_tokens": 500]
    ] as Object]
  }

  @Test func cacheAndReasoningAreNotDoubleCounted() throws {
    let batch = DescriptionUsage(director: astra, response: response, tracks: 10)
    #expect(batch.tokens?.input == 5000)
    #expect(batch.tokens?.output == 1500)
    #expect(batch.tokens?.reasoning == 500)
    #expect(abs(try #require(batch.estimatedUSD) - 0.0964) < 1e-10)

    let claude = Director(provider: .anthropic, model: "claude-sonnet-5-5", key: "", web: false)
    let reply: Object = ["usage": ["input_tokens": 1000, "output_tokens": 100,
      "cache_read_input_tokens": 500, "cache_creation_input_tokens": 200,
      "cache_creation": ["ephemeral_5m_input_tokens": 150, "ephemeral_1h_input_tokens": 50]] as Object]
    let other = DescriptionUsage(director: claude, response: reply, tracks: 5)
    #expect(other.tokens?.input == 1700)
    #expect(abs(try #require(other.estimatedUSD) - 0.003625) < 1e-10)
  }

  @Test func unknownPriceAndMissingCountsAreVisible() throws {
    var reply = response
    reply["model"] = "gpt-6.3-astra-unknown"
    var total = DescriptionTotals()
    total.add(.init(director: astra, response: reply, tracks: 10))
    #expect(total.input == 5000 && total.unpriced == 1 && total.summary.contains("unavailable"))
    total.add(.init(director: astra, response: [:], tracks: 10))
    total.add(.init(director: astra, response: response, tracks: 10))
    #expect(total.responses == 3 && total.missingUsage == 1 && total.unpriced == 2)
    #expect(total.summary.contains("partial"))
    #expect(total.input == 10000 && total.output == 3000)
    #expect(DescriptionUsage.Tokens(provider: .openAI, usage: ["input_tokens": true, "output_tokens": 2]) == nil)
    #expect(DescriptionUsage.Tokens(provider: .openAI, usage: ["input_tokens": 5, "output_tokens": 1,
            "input_tokens_details": ["cached_tokens": 6]]) == nil)
  }

  @Test func describeSavesOnlyNewUsageAndKeepsRejectedResponseCounts() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = dir.appendingPathComponent("memory.sqlite")
    let songs = (1...11).map { Song(id: String($0), title: "Track \($0)", url: URL(fileURLWithPath: #filePath)) }
    let lib = Catalog(songs, memoryURL: db)
    var director = astra
    director.descriptionEffort = .high
    director.accountToken = { "test" }
    var calls = 0
    director.streamTransport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      #expect(body["stream"] as? Bool == true)
      #expect((body["reasoning"] as? Object)?["effort"] as? String == "high")
      let input = try #require((body["input"] as? [Object])?.first?["content"] as? String)
      let records = try #require(try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [Object])
      let rows: [Object] = records.map { ["id": $0["id"]!, "character": "Bright", "basis": "inferred",
                                           "tags": ["breakbeat"], "next": ["dub"]] }
      let text = calls == 2 ? "unusable" : try Director.json(rows)
      let block: Object = ["type": "output_text", "text": text]
      var reply = response
      reply["reasoning"] = ["effort": "high"]
      reply["status"] = "completed"
      reply["output"] = [["type": "message", "content": [block]] as Object]
      var stream = AccountStream()
      let event: Object = ["type": "response.completed", "response": reply]
      let data = try #require(try stream.terminal("data: " + Director.json(event)))
      return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let first = try await ConnectionAnalysis.run(lib, director: director, limit: 10) { _ in }
    #expect(first.saved == 10 && first.usage.input == 5000)
    await #expect(throws: PlayerIssue.self) {
      _ = try await ConnectionAnalysis.run(lib, director: director, limit: 10) { _ in }
    }
    let failed = try MusicMemory(db).descriptionTotals()
    #expect(failed.responses == 2 && failed.last?.tracks == 1)
    #expect(failed.last?.requestedEffort == .high && failed.last?.reportedEffort == "high")
    #expect(failed.reasoning == 1000 && failed.reportedReasoningCounts == 2)
    #expect(try ConnectionAnalysis.load(lib).profiles["1"]?.interpretation?.requestedEffort == .high)
    #expect(try ConnectionAnalysis.load(lib).interpreted == 10)
    let last = try await ConnectionAnalysis.run(lib, director: director, limit: 10) { _ in }
    #expect(last.saved == 1 && last.usage.responses == 1)
    _ = try await ConnectionAnalysis.run(lib, director: director, limit: 10) { _ in }
    let total = try MusicMemory(db).descriptionTotals()
    #expect(calls == 3 && total.responses == 3 && total.input == 15000 && total.output == 4500)
    #expect(abs(total.usd - 3 * 0.0964) < 1e-10)
    director.streamTransport = { _ in
      var stream = AccountStream()
      let event: Object = ["type": "response.incomplete", "response": response]
      _ = try stream.terminal("data: " + Director.json(event))
      throw PlayerIssue("Expected a stream error")
    }
    let extra = Song(id: "extra", title: "Another track", url: URL(fileURLWithPath: #filePath))
    let extended = Catalog(songs + [extra], memoryURL: db)
    await #expect(throws: PlanFailure.self) {
      _ = try await ConnectionAnalysis.run(extended, director: director, limit: 10) { _ in }
    }
    #expect(try MusicMemory(db).descriptionTotals().input == 20000)
    #expect(try ConnectionAnalysis.load(extended).interpreted == 11)
  }
}
