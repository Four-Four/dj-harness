import Foundation
import Testing
@testable import FourFourRadio

@MainActor struct SetReviewTests {
  private let domain = "set-review-" + UUID().uuidString
  private var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent(domain) }
  private var url: URL { root.appendingPathComponent("memory.sqlite") }
  private var songs: [Song] {
    (0...12).map { Song(id:"t\($0)", title:"Tune \($0)", artist:"Player \($0)", bpm:120, url:root) }
  }
  private var catalog: Catalog { Catalog(songs, memoryURL:url) }
  private var archive: PlayedSet {
    PlayedSet(frames: 4_800_000, cues: [
      .init(frame:0,deck:1,title:"Tune 0",artist:"Player 0",source:1.2),
      .init(frame:960_000,deck:4,title:"Tune 2",artist:"Player 2",source:71.125,layer:true,stem:"drums",loop:16),
      .init(frame:1_920_000,deck:2,title:"Tune 1",artist:"Player 1",source:31.8)
    ])
  }
  private func store() throws -> UserDefaults {
    let prefs = try #require(UserDefaults(suiteName:domain))
    prefs.set(true,forKey:"folderMode")
    return prefs
  }
  private func clean() {
    UserDefaults(suiteName:domain)?.removePersistentDomain(forName:domain)
    try? FileManager.default.removeItem(at:root)
  }
  private func report(_ db: MusicMemory, _ ids: [String], key: String = "listen", tags: [String] = ["listening"],
                      source: String = "DJ excerpt · Passage rehearsal 123", text: String = "The bell continues under the piano.") throws {
    _ = try db.save(["key":key,"source":source,"text":text,"track_ids":ids,"tags":tags], known:Set(ids))
  }
  private func fixture() throws -> MusicMemory {
    let db = try MusicMemory(url)
    try db.recordMix(from:"t0",to:"t1",style:"Passage",finish:200)
    try report(db,["t0","t1","t2"])
    return db
  }
  private func response(_ kind:String, report:Int=1) -> String {
    #"[{"item":1,"decision":"\#(kind)","report":\#(report),"reason":"Keep the bell over the piano."}]"#
  }
  private func wait(_ condition: () -> Bool) async throws {
    for _ in 0..<250 {
      if condition() { return }
      try await Task.sleep(for:.milliseconds(20))
    }
    throw PlayerIssue("Review did not reach the expected state.")
  }

  @Test func presentedMasterNotesUsePlayedOrderEvenWhenIDsAreSorted() throws {
    defer { clean() }
    let db = try MusicMemory(url)
    try db.recordMix(from:"t1",to:"t0",style:"Passage",finish:110)
    try report(db,["t0","t1"],tags:["listening","audition"],source:"DJ excerpt · Presented master recent · 42s")
    let batch = try SetReview.prepare(db,catalog:catalog,sets:[])
    #expect(batch.items.count == 1 && batch.input.contains("Presented master"))
    #expect(batch.items.first?.mix.from == "t1" && batch.items.first?.mix.to == "t0")
  }

  @Test func historicalCuesRecoverLoopsAndRequireBothExactCredits() throws {
    defer { clean() }
    let db = try fixture()
    let batch = try SetReview.prepare(db,catalog:catalog,sets:[archive])
    #expect(batch.items.count == 1)
    #expect(batch.items[0].layers == ["t2"])
    #expect(batch.input.contains("\"loop_beats\":16"))
    #expect(batch.input.contains("\"relative_s\":-20"))
    #expect(batch.input.contains("\"incoming_position_s\":31.8"))
    #expect(!batch.input.contains(root.path))
    let ambiguous = Catalog(songs + [Song(id:"dup",title:"Tune 0",artist:"Player 0",url:root)])
    #expect(try !SetReview.prepare(db,catalog:ambiguous,sets:[archive]).input.contains("performances"))
    var current = archive
    current.cues[0].trackID = "t0"
    #expect(try SetReview.prepare(db,catalog:ambiguous,sets:[current]).items[0].layers.contains("t2"))
    #expect(try SetReview.pending(db,catalog:Catalog(Array(songs.dropFirst()))).isEmpty)
    #expect(try SetReview.pending(db,catalog:catalog,since:Date().addingTimeInterval(5)).isEmpty)
  }

  @Test func performanceAndJointEvidenceRequiredAndDirectionPreserved() throws {
    defer { clean() }
    let db = try MusicMemory(url)
    try report(db,["t1","t0"],tags:["audition","listening"], source:"Beat audition")
    #expect(try db.reviewCandidates().isEmpty)
    try db.recordMix(from:"t0",to:"t1",style:"Beat mix",finish:190)
    try report(db,["t0"],key:"single")
    try report(db,["t0","t1"],key:"idea",tags:["plan"])
    #expect(try db.reviewCandidates().isEmpty)
    try report(db,["t1","t0"],key:"older",tags:["listening","audition"],source:"DJ excerpt · Four-deck rehearsal 12")
    let batch = try SetReview.prepare(db,catalog:catalog,sets:[])
    #expect(batch.items.first?.evidence.map(\.key) == ["older"])
    let decisions = try batch.validate(response("recommend"), model:"Model A")
    let result = try db.commitReview(decisions)
    #expect(result.checked == 1 && result.added == 1)
    let reopened = try MusicMemory(url)
    #expect(try reopened.reviewCandidates().isEmpty)
    let saved = try #require(reopened.connectionNotes().first)
    #expect(saved.trackIDs == ["t0","t1"] && saved.key == MusicNote.pairKey("t0","t1"))
    #expect(try reopened.commitReview(decisions).checked == 0)
    try reopened.recordMix(from:"t0",to:"t1",style:"Beat mix",finish:196)
    #expect(try reopened.reviewCandidates().first?.plays == 2)
    #expect(try db.commitReview(decisions).checked == 0)
    let second = try SetReview.prepare(reopened,catalog:catalog,sets:[])
    #expect(second.items[0].existing?.key == saved.key)
    let repeatReview = try reopened.commitReview(second.validate(response("recommend"), model:"Model B"))
    #expect(repeatReview.added == 0)
    #expect(try reopened.connectionNotes().first?.source == saved.source)
    #expect(try reopened.pendingCount() == 2)
  }

  @Test func cautionAndLayerIdeasAreSearchableWithoutBecomingRecommendations() throws {
    defer { clean() }
    let db = try fixture()
    try report(db,["t0","t1"],key:"already",tags:["play-next"],text:"Original cue")
    let batch = try SetReview.prepare(db,catalog:catalog,sets:[archive])
    let result = try db.commitReview(batch.validate(response("caution"),model:"Test"))
    #expect(result.checked == 1 && result.added == 0)
    #expect(try db.connectionNotes().map(\.text) == ["Original cue"])
    let previous = try #require(db.pastMixes(from: "t0",to: "t1").first)
    #expect((previous["set_review"] as? Object)?["kind"] as? String == "caution")
    #expect(try db.pastMixes(from:"t1",to:"t0").isEmpty)
    #expect(try db.recall(tracks:["t2"]).first?.tags.contains("caution") == true)
    for i in 0..<6 { try report(db,["t0","t1"],key:"later-\(i)") }
    let notes = try db.playbackNotes(tracks:["t0","t1"],scope:.queue)
    #expect(notes.recordings.first?.tags.contains("caution") == true)
    var ctx = Object()
    _ = notes.add(to:&ctx,excluding:[],compact:true)
    #expect(try Director.json(ctx).contains("caution"))
  }

  @Test func invalidIncompleteAndStaleResponsesCannotConsumeOrCorruptTheBacklog() throws {
    defer { clean() }
    let db = try fixture()
    let batch = try SetReview.prepare(db,catalog:catalog,sets:[])
    for answer in ["", "[]", "{}", response("recommend",report:2), response("incorrect"),
                   #"[{"item":1,"decision":"skip"},{"item":1,"decision":"skip"}]"#] {
      #expect(throws:PlayerIssue.self) { try batch.validate(answer,model:"Test") }
    }
    try report(db,["t0","t1"],text:"Revised report")
    #expect(try db.commitReview(batch.validate(response("recommend"),model:"Test")).checked == 0)
    let fresh = try SetReview.prepare(db,catalog:catalog,sets:[])
    let skipped = try db.commitReview(fresh.validate(#"[{"item":1,"decision":"skip"}]"#,model:"Test"))
    #expect(skipped.checked == 1 && skipped.saved.isEmpty)
    #expect(try db.connectionNotes().isEmpty)
    #expect(try MusicMemory(url).reviewCandidates().isEmpty)
  }

  @Test func batchesAreBoundedAndResumeAcrossRelaunch() throws {
    defer { clean() }
    let db = try MusicMemory(url)
    for i in 0...9 {
      try db.recordMix(from:"t\(i)",to:"t\(i+1)",style:"Passage",finish:83)
      try report(db,["t\(i)","t\(i+1)"],key:"e\(i)")
    }
    let first = try SetReview.prepare(db,catalog:catalog,sets:[])
    #expect(first.items.count == SetReview.batchSize && first.pending == 10)
    let rows = (1...first.items.count).map { ["item":$0,"decision":"skip"] as Object }
    _ = try db.commitReview(first.validate(Director.json(rows),model:"First"))
    let second = try SetReview.prepare(MusicMemory(url),catalog:catalog,sets:[])
    #expect(second.items.count == 2 && second.pending == 2)
    #expect(Set(first.items.map(\.mix.from)).isDisjoint(with: second.items.map(\.mix.from)))
  }
}

extension SetReviewTests {
  private func simulated(_ result: String, count: @escaping () -> Void = {}) -> Director {
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:true)
    director.transport = { request in
      count()
      let raw = try #require(request.httpBody)
      let body = try #require(try JSONSerialization.jsonObject(with: raw) as? Object)
      #expect(body["tools"] == nil && body["store"] as? Bool == false)
      #expect((body["reasoning"] as? Object)?["effort"] as? String == "low")
      #expect(!String(decoding:raw,as:UTF8.self).contains("input_audio"))
      let block: Object = ["type":"message","content":[["type":"output_text","text":result]]]
      let reply: Object = ["output":[block],"usage":["input_tokens":2450,"output_tokens":170]]
      return (try JSONSerialization.data(withJSONObject:reply),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    return director
  }

  @Test func historyWaitsForPermissionAndUpdatesTheGraphEvenWhileStopped() async throws {
    defer { clean() }
    let prefs = try store()
    let db = try fixture()
    var count = 0
    let dj = simulated(response("recommend")) { count += 1 }
    let station = Station(defaults:prefs,directorFactory:{ dj })
    station.catalog = catalog
    station.catalog.graph = try MusicGraph(catalog:catalog,profiles:[:])
    station.setDJPolicy(.manual)
    station.reviews.refresh(station)
    try await wait { station.reviews.pending == 1 }
    #expect(count == 0 && !station.reviews.active)
    station.reviews.startHistory(station)
    try await wait { station.researchBudget.question != nil }
    #expect(count == 0)
    station.send("1 request")
    try await wait { station.catalog.graph.pairingCount == 1 }
    #expect(count == 1 && station.researchBudget.used == 1)
    #expect(station.work.history.first?.kind == .review && station.work.history.first?.replies == 1)
    #expect(station.work.history.first?.receipts.first?.contains("Pairing") == true)
    #expect(station.lines.isEmpty && !station.audio.playing && station.audio.upcoming.isEmpty)
    #expect(try db.reviewCandidates().isEmpty)
    station.reviews.startHistory(station)
    try await wait { !station.reviews.active }
    #expect(count == 1 && station.researchBudget.question == nil)
  }

  @Test func autoReviewLeavesOlderMixesForAnExplicitRequestAndUsesHourlyMeter() async throws {
    defer { clean() }
    let prefs = try store()
    let db = try fixture()
    let dj = simulated(response("technique"))
    let station = Station(defaults:prefs,directorFactory:{ dj })
    station.catalog = catalog
    station.spending.configure(dj.provider,dj.model,dj.access)
    try db.recordMix(from:"t1",to:"t2",style:"Beat mix",finish:144)
    try report(db,["t1","t2"],key:"new")
    station.reviews.played(station,directed:true)
    #expect(!station.reviews.active)
    station.reviews.finishRecent(station,delay:0)
    try await wait { station.work.history.first?.kind == .review }
    #expect(station.spending.spent > 0 && station.spending.spent < 0.1)
    #expect(try db.reviewCandidates().map(\.from) == ["t0"])
    #expect(try db.recall(tracks:["t2"]).first?.tags.contains("technique") == true)
    station.reviews.automatic = false
    #expect(!SetReviewQueue(prefs).automatic)
    station.reviews.played(station,directed:true)
    station.reviews.finishRecent(station,delay:0)
    #expect(!station.reviews.active)
  }

  @Test func stopAndAccountChangeRejectLateResultsAndProtectLocalMode() async throws {
    defer { clean() }
    let db = try fixture()
    let prefs = try store()
    var calls = 0
    var dj = simulated(response("recommend"))
    let underlying = dj.transport
    dj.transport = { request in
      calls += 1
      try? await Task.sleep(for:.milliseconds(150))
      return try await underlying(request)
    }
    let station = Station(defaults:prefs,directorFactory:{ dj })
    station.catalog = catalog
    station.setDJPolicy(.local)
    station.reviews.startHistory(station)
    #expect(!station.reviews.active && calls == 0)
    station.setDJPolicy(.discovery)
    station.spending.configure(dj.provider,dj.model,dj.access)
    station.reviews.startHistory(station)
    try await wait { calls == 1 }
    station.stopResearch()
    try await Task.sleep(for:.milliseconds(210))
    #expect(!station.reviews.active && station.work.current == nil)
    #expect(try db.reviewCandidates().count == 1)
    #expect(try db.connectionNotes().isEmpty)
    station.reviews.startHistory(station)
    #expect(!station.reviews.active)
    station.resumeResearch()
    station.reviews.startHistory(station)
    try await wait { calls == 2 }
    station.applyModel(provider:.anthropic,access:.apiKey,profile:"",model:"fixture",key:"test",remember:false)
    try await Task.sleep(for:.milliseconds(210))
    #expect(!station.reviews.active && station.work.current == nil)
    #expect(try db.reviewCandidates().count == 1)
  }

  @Test func noOptionalReviewCanLockOutPlaybackOrTakeTheLastCredit() throws {
    defer { clean() }
    let ledger = DJSpending(try store())
    ledger.configure(.openAI,"gpt-6.3-astra",.apiKey)
    ledger.set(.background)
    #expect(throws:DJSpending.Exhausted.self) {
      try ledger.reserve(inputBytes:54000,audioSeconds:0,web:false,provider:.openAI,model:"gpt-6.3-astra",review:true)
    }
    #expect(!ledger.paused && ledger.mayStart && ledger.spent == 0)
    _ = try ledger.reserve(inputBytes:8000,audioSeconds:0,web:false,provider:.openAI,model:"gpt-6.3-astra")
  }
}
