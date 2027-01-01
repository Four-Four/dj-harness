// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

struct LivePlanningTests {
  typealias Part = PassageDraft.Part
  let fixture = PassageTests()
  private func link(_ a: String, _ b: String, cue: Double = 0) -> [Part] {
    [Part(deck:1,id:a,start:0,end:6,cue_seconds:cue,lead_beat:0),
     Part(deck:2,id:b,start:2,end:8,cue_seconds:1,lead_beat:4)]
  }
  private func sections() throws -> [Object] {
    let first = try JSONSerialization.jsonObject(with:JSONEncoder().encode(link("a","b")))
    let second = try JSONSerialization.jsonObject(with:JSONEncoder().encode(link("b","c")))
    return [["parts":first],["parts":second,"join":"bar"]]
  }
  private func decode(_ json: String) throws -> Object {
    try #require(JSONSerialization.jsonObject(with:Data(json.utf8)) as? Object)
  }

  @Test func preparedBarsExcludeHolesAndUnreachableScores() throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try fixture.library()
    let order = ["a","b","c","d"].map { songs[$0]! }
    let first = try DeckPassage.resolve("first",.init(parts:link("a","b")),songs:songs)
    let second = try DeckPassage.resolve("second",.init(parts:link("b","c",cue:6)),songs:songs)
    let last = try DeckPassage.resolve("last",.init(parts:link("c","d",cue:4)),songs:songs)
    let rack = PassageRack(), deck = try MixDeck(order[0])
    let live = PassageStart(deck,at:0,rate:1)
    #expect(rack.coverage(live).bars == 0)
    try rack.armBatch([try PassagePlayer(last)],order:order,current:deck,busy:false,live:live)
    #expect(rack.coverage(live).disconnected == 1 && rack.coverage(live).bars == 0)
    try rack.armBatch([try PassagePlayer(first),try PassagePlayer(second)],order:order,current:deck,busy:false,live:live)
    let captured = rack.coverage(live)
    #expect(captured.count == 3 && captured.disconnected == 0)
    #expect(captured.bars == 6 && captured.continuousBars == 2 && captured.firstGapBars == 1)
    #expect(captured.seconds == 12)
    let running = try #require(rack.start("a"))
    running.bind(deck,order:order)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:1024))
    for _ in 0..<10 { _ = try running.render(buffer) }
    #expect(rack.coverage(live).bars < 6 && rack.coverage(live).bars > 5)
    try running.endOnLead("first",beat:1,length:1)
    #expect(rack.coverage(live).bars < 0.5 && rack.coverage(live).disconnected == 2)
  }

  @Test func rejectedBatchKeepsTheEntirePriorChain() throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try fixture.library(), rack = PassageRack()
    let order = ["a","b","c"].map { songs[$0]! }, deck = try MixDeck(order[0])
    func make(_ key: String, _ a: String, _ b: String, _ cue: Double) throws -> PassagePlayer {
      try PassagePlayer(DeckPassage.resolve(key,.init(parts:link(a,b,cue:cue)),songs:songs))
    }
    let first = try make("first","a","b",0), second = try make("second","b","c",4)
    try rack.armBatch([first,second],order:order,current:deck,busy:false,live:nil)
    let revised = try make("replace","a","b",1), invalid = try make("too-early","b","c",3)
    let before = rack.recent
    #expect(throws:PlayerIssue.self) {
      try rack.armBatch([revised,invalid],order:order,current:deck,busy:false,live:nil)
    }
    #expect(rack.waiting["a"] === first && rack.waiting["b"] === second)
    #expect(rack.recent == before)
    try rack.armBatch([revised,try make("new","b","c",6)],order:order,current:deck,busy:false,live:nil)
    #expect(rack.waiting["a"] === revised && rack.waiting["b"]?.score.name == "new")
  }

  @Test @MainActor func scheduleAndEditAcrossTurns() async throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try fixture.library(), library = Catalog(Array(songs.values))
    let hardware = RouteFixture([RouteFixture.local]), output = hardware.output()
    defer { output.setPlaying(false) }
    output.setMixPoints(true)
    let order = ["a","b","c"].map { songs[$0]! }
    output.enqueue(order,replace:true,prepared:try MixDeck(order[0]))
    let origin = try #require(try decode(await output.performance(.status,seek:nil,origin:nil))["producer_id"] as? String)
    #expect(origin == "a")
    var state = OutputState()
    output.onChange = { state = $0 }
    output.setPlaying(false)
    try await fixture.waitFor { state.head.playID != nil }
    let head = state.head.playID, access = PassageAccess(state.passageOrigin)
    let turn = DJTurn(messages:[],playing:true,deckControl:{ action in
      await output.performance(action,seek:nil,origin:head,access:access)
    })
    let studio = PassageStudio()
    var initial = try sections()
    initial[1]["revisit_stems"] = ["c"]
    let result = try await studio.arrange(["sections":initial,"schedule":true],dj:turn,
      library:library,active:songs,known:{ _ in true })
    let accepted = try decode(result)
    #expect(accepted["scheduled"] as? Bool == true && accepted["arranged_bars"] as? Double == 4)
    let ids = try #require(accepted["use_passages"] as? [String])
    try #require(ids.count == 2)
    let next = PassageStudio()
    let status = try decode(await output.performance(.status,seek:nil,origin:head))
    #expect((status["coverage"] as? Object)?["continuous_bars"] as? Double == 4)
    let pending = try #require((status["coverage"] as? Object)?["stem_watches"] as? [Object])
    #expect(pending.first?["passage"] as? String == ids[1])
    #expect(pending.first?["revisit_stems"] as? [String] == ["b","c"])
    let sectionsReady = try #require(accepted["sections"] as? [Object])
    let leads = try #require(sectionsReady[1]["lead_stems"] as? [Object])
    #expect(leads.compactMap { $0["id"] as? String } == ["b","c"])
    #expect(leads.compactMap { $0["deck"] as? Int } == [1,2])
    let compact = try await next.perform("deck_status",args:["compact":true],dj:turn,
      library:library,active:songs,allowance:0,known:{ _ in true })
    let pendingLeads = try #require(try decode(compact.0)["lead_stems"] as? [Object])
    #expect(pendingLeads.filter { $0["passage"] as? String == ids[1] }.count == 2)
    let late = try await next.perform("compose_passage",args:["based_on":ids[1],"revisit_stems":[]],
      dj:turn,library:library,active:songs,allowance:0,known:{ _ in true })
    let lateID = try #require(try decode(late.0)["passage"] as? String)
    let edited = try await next.perform("compose_passage",args:["based_on":ids[1],"edits":[
      ["part":1,"move":["beat":2,"low":0.4]] as Object]],dj:turn,library:library,active:songs,
      allowance:0,known:{ _ in true })
    let replacement = try #require(try decode(edited.0)["passage"] as? String)
    #expect(try decode(edited.0)["replaces"] as? String == ids[1])
    let outcome = try await next.perform("schedule_passage",args:["passage":replacement],dj:turn,
      library:library,active:songs,allowance:0,known:{ _ in true })
    #expect(outcome.0.hasPrefix("Scheduled"))
    let stale = try await next.perform("schedule_passage",args:["passage":lateID],dj:turn,
      library:library,active:songs,allowance:0,known:{ _ in true })
    #expect(stale.0.contains("pending passage or lead order changed"))
    let rejected = try decode(await next.arrange(["sections":[["passage":lateID]],"schedule":true],
      dj:turn,library:library,active:songs,known:{ _ in true }))
    #expect(rejected["scheduled"] as? Bool == false)
    var bad = try sections()
    bad[1]["join"] = "impossible"
    let failure = try decode(await studio.arrange(["sections":bad,"schedule":true],dj:turn,
      library:library,active:songs,known:{ _ in true }))
    #expect(failure["failed_section"] as? Int == 2 && failure["scheduled"] as? Bool == false)
    let live = try decode(await output.performance(.status,seek:nil,origin:head))
    let watches = try #require((live["coverage"] as? Object)?["stem_watches"] as? [Object])
    #expect(watches.first?["passage"] as? String == replacement)
    #expect(watches.first?["revisit_stems"] as? [String] == ["b","c"])
    #expect(Set((live["scheduled"] as? [Object] ?? []).compactMap { $0["passage"] as? String }) == [ids[0],replacement])
  }

  @Test @MainActor func extendAPlayingQueueAndRejectStaleTailWithoutChangingIt() async throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try fixture.library(), library = Catalog(Array(songs.values))
    let hardware = RouteFixture([RouteFixture.local]), output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState()
    output.onChange = { state = $0 }
    output.setMixPoints(true)
    output.enqueue([songs["a"]!,songs["b"]!],replace:true,start:true,prepared:try MixDeck(songs["a"]!))
    try await fixture.waitFor { state.playing && state.head.playID != nil && state.upcoming.count == 1 }
    let head = state.head.playID, access = PassageAccess(state.passageOrigin)
    let turn = DJTurn(messages:[],playing:true,deckControl:{ action in
      await output.performance(action,seek:nil,origin:head,access:access)
    })
    let dj = Director(provider:.openAI,model:"offline",key:"fixture",web:false)
    let session = SelectionSession(director:dj,catalog:library,history:[],current:songs["a"],excluded:["a"],
      recent:[],playback:state.head,queued:[songs["b"]!],listenerTurn:true,clipSeconds:0,mixPoints:true,placement:.idle,dj:turn)
    let rows = try JSONSerialization.jsonObject(with:JSONEncoder().encode(link("b","c",cue:12)))
    let args: Object = ["sections":[["parts":rows]],"append_ids":["c"],"schedule":true]
    let denied = try await session.studioTool("arrange_set",args,reply:.init())
    #expect(denied?.contains("eligible") == true)
    session.seen.insert("c")
    let ok = try #require(try await session.studioTool("arrange_set",args,reply:.init()))
    #expect(try decode(ok)["scheduled"] as? Bool == true)
    #expect(session.queued.map(\.id) == ["b","c"])
    try await fixture.waitFor { state.upcoming.count == 2 }
    let studio = PassageStudio()
    let before = try decode(await output.performance(.status,seek:nil,origin:head))
    let stale = try await studio.arrange(args,dj:turn,library:library,active:songs,additions:[songs["c"]!],known:{ _ in true })
    #expect(try decode(stale)["scheduled"] as? Bool == false)
    let after = try decode(await output.performance(.status,seek:nil,origin:head))
    #expect(before["order"] as? [String] == after["order"] as? [String])
    #expect((before["scheduled"] as? NSArray) == (after["scheduled"] as? NSArray))
  }

  @Test @MainActor func refreshAfterUnpredictedHandoverButNeverAfterSkipOrSeek() async throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try fixture.library(), order = ["a","b","c"].map { songs[$0]! }
    let hardware = RouteFixture([RouteFixture.local]), output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState()
    output.onChange = { state = $0 }
    output.setMixPoints(true)
    output.enqueue(order,replace:true,prepared:try MixDeck(order[0]))
    try await fixture.waitFor { state.head.playID != nil }
    let play = state.head.playID
    let access = PassageAccess(state.passageOrigin)
    let first = try DeckPassage.resolve("first",.init(parts:link("a","b")),songs:songs)
    let second = try DeckPassage.resolve("second",.init(parts:link("b","c",cue:6)),songs:songs)
    _ = await output.performance(.arm(try PassagePlayer(first)),seek:nil,origin:play)
    output.setPlaying(true)
    try await fixture.waitFor { state.head.song?.id == "b" }
    let stale = await output.performance(.validate([second]),seek:nil,origin:play,access:access)
    #expect(stale.contains("live performance changed"))
    _ = await output.performance(.status,seek:nil,origin:play,access:access)
    let valid = await output.performance(.arm(try PassagePlayer(second)),seek:nil,origin:play,access:access)
    #expect(valid.hasPrefix("Scheduled"))
    let previous = try #require(access.snapshot)
    output.next()
    _ = await output.performance(.status,seek:nil,origin:play,access:access)
    let refused = await output.performance(.validate([second]),seek:nil,origin:play,access:access)
    #expect(refused.contains("redirected"))
    access.observe(PassageOrigin(seek:UUID(),generation:previous.generation))
    #expect(access.snapshot?.seek == previous.seek && access.snapshot?.generation == previous.generation)
  }

  @Test func refillThresholdIsNotAPaidPollingLoop() {
    var reserve = PlanningReserve()
    func due(_ value: PerformanceCoverage, lead: UUID) -> Bool { reserve.due(value,lead:lead) }
    let a = UUID(), b = UUID()
    #expect(!due(.init(),lead:a))
    reserve.set(64)
    #expect(!due(.init(bars:70),lead:a))
    #expect(due(.init(bars:63),lead:a))
    for _ in 0..<100 { #expect(!due(.init(bars:63),lead:a)) }
    #expect(!due(.init(bars:96),lead:a))
    #expect(due(.init(bars:62),lead:a))
    #expect(!due(.init(),lead:a))
    #expect(due(.init(),lead:b))
    reserve.set(0)
    #expect(!due(.init(),lead:a))
  }

  @Test @MainActor func feedbackDuringRehearsalAndAtCommit() async throws {
    let name = "planning-feedback-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:name))
    defer {
      defaults.removePersistentDomain(forName:name)
      try? FileManager.default.removeItem(at:fixture.root)
    }
    defaults.set(true,forKey:"folderMode")
    let songs = try fixture.library()
    let hardware = RouteFixture([RouteFixture.local]), output = hardware.output()
    defer { output.setPlaying(false) }
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    weak var receiver: Station?
    var calls = 0
    var edits = try sections()
    let cue = "Listen for the drums coming back."
    let opening = "The first two records share a bass figure."
    edits[0]["chat_cues"] = [["beat":2,"text":cue] as Object]
    director.transport = { request in
      calls += 1
      let body = try #require(JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let inputs = try #require(body["input"] as? [Object])
      let name: String, args: Object
      switch calls {
      case 1:
        #expect(try AstraPayload.developer(body).contains("post_chat"))
        name = "list_tracks"; args = [:]
      case 2:
        #expect(await MainActor.run { receiver?.lines.last?.text == opening && receiver?.working == true })
        name = "arrange_set"; args = ["sections":edits]
        await MainActor.run {
          receiver?.send("now you're finally going")
          receiver?.send("bring those vocals back later")
        }
        try Task.checkCancellation()
      case 3:
        let content = try #require(inputs.compactMap { $0["content"] as? String }.first(where:{ $0.contains("now you're finally going") }))
        #expect(content.contains("bring those vocals back later"))
        let raw = try #require(inputs.compactMap { $0["output"] as? String }.last)
        let ids = try #require(try decode(raw)["use_passages"] as? [String])
        #expect(ids.count == 2 && hardware.blocks.isEmpty)
        name = "start_opening"; args = ["id":"a","use_passages":ids]
      case 4:
        let raw = try #require(inputs.compactMap { $0["output"] as? String }.last)
        let result = try decode(raw)
        #expect(result["started"] as? String == "a" && result["queued"] as? [String] == ["b","c"])
        #expect(inputs.compactMap { $0["content"] as? String }.filter { $0.contains("now you're finally going") }.count == 1)
        // Simulate a slow provider while the arranged audio keeps playing.
        try await fixture.waitFor { receiver?.lines.last?.text == cue }
        #expect(await MainActor.run { receiver?.working == true })
        await MainActor.run { receiver?.send("what are those drums?") }
        name = "choose_tracks"; args = ["ids":["d"],"queue_action":"append","reason":opening]
      case 5:
        #expect(try Director.json(inputs).contains("what are those drums?"))
        name = "reply"; args = ["message":"The opening drums."]
      default: throw PlayerIssue("Unexpected new request")
      }
      let call: Object = ["type":"function_call","name":name,"arguments":try Director.json(args),"call_id":"batch-\(calls)"]
      let chat: Object = ["type":"function_call","name":"post_chat","call_id":"early",
                          "arguments":try Director.json(["message":opening])]
      return (try JSONSerialization.data(withJSONObject:["output":calls == 1 ? [chat,call] : [call]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let station = Station(defaults:defaults,output:output,directorFactory:{ director })
    receiver = station
    station.catalog = Catalog(Array(songs.values))
    station.send("Play the demo")
    try await fixture.waitFor { !station.working }
    #expect(calls == 5)
    #expect(station.issue == nil)
    #expect(station.lines.filter { !$0.listener }.map(\.text) == [opening,cue,"The opening drums."])
    #expect(station.work.history.allSatisfy { $0.outcome != "Stopped" })
    try await fixture.waitFor { station.audio.playing && !hardware.blocks.isEmpty }
    #expect(station.audio.coverage.count == 2)
    #expect(station.audio.upcoming.map(\.id) == ["b","c","d"])
    station.stopDJ()
  }

  @Test @MainActor func transportAndUrgentChangesRetainPriority() {
    #expect(ListenerInbox.interrupts("Skip!"))
    #expect(ListenerInbox.interrupts("Pause"))
    #expect(ListenerInbox.interrupts("/now switch to soul"))
    #expect(!ListenerInbox.interrupts("skip the drum loop next time"))
    #expect(!ListenerInbox.interrupts("now you're finally going"))
  }

  @Test func storageLimitsAndSafeErrors() throws {
    let file = fixture.root.appendingPathComponent("limit")
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    try StemBudget.setGB(320,at:file)
    #expect(StemBudget.selectedGB(at:file) == 320)
    #expect(throws:PlayerIssue.self) { try StemBudget.setGB(0,at:file) }
    let frames: Int64 = 48_000*360
    let excerpt = try StemSet(["model":"bs_roformer","start_seconds":10,"seconds":20])
    let full = StemBudget.required(frames:frames,rate:48000,set:.bs)
    let short = StemBudget.required(frames:frames,rate:48000,set:excerpt)
    let used: Int64 = 255_746_035_712, maximum: Int64 = 256_000_000_000
    try StemBudget.validate(required:short,used:used,limit:maximum)
    try StemBudget.validate(required:full,used:used,limit:320_000_000_000)
    do {
      try StemBudget.validate(required:full,used:used,limit:maximum)
      Issue.record("Large full-track request incorrectly accepted")
    } catch {
      let reason = RadioStems.failure(error)
      #expect(reason.contains("253 MB") && reason.contains("256 GB"))
    }
    #expect(!RadioStems.failure(PlayerIssue("/private/example/source.wav")).contains("/private"))
    #expect(RadioStems.failure(StemWorker.Failure.worker(9)).contains("status 9"))
  }
}

extension LivePlanningTests {
  @Test func openingDeadlineUsesTheVerifiedCueAndLeavesRoomForShortTracks() throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    var a = try fixture.tone("a",100), b = try fixture.tone("b",700)
    // Use a longer source to distinguish the provisional window, the
    // verified backup and the hard limit for an end blend.
    let lead = try MixDeck(fixture.tone("long",100,seconds:320))
    var hold = try #require(OpeningReservation(lead:lead,next:b))
    #expect(hold.earliestBackup == 128 && hold.deadline == 126)
    hold.backup = ScheduledMix(exit:240,overlap:.init(delay:0,entry:20,rate:1,seconds:64,matched:true))
    #expect(hold.deadline == 238)
    #expect(hold.info(at:143,rate:1)["seconds_left"] as? Double == 95)
    a.mixIntent.exitBefore = 14
    #expect(try OpeningReservation(lead:MixDeck(a),next:b) == nil)
    b.handover = .cut
    #expect(OpeningReservation(lead:lead,next:b) == nil)
  }

  @Test @MainActor func stationReleasesThePairOnReplyAndProviderFailure() async throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try fixture.library()
    for fails in [true,false] {
      let domain = "opening-pair-" + UUID().uuidString
      let defaults = try #require(UserDefaults(suiteName:domain))
      defer { defaults.removePersistentDomain(forName:domain) }
      defaults.set(true,forKey:"folderMode")
      let output = RouteFixture([RouteFixture.local]).output()
      defer { output.setPlaying(false) }
      var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
      var calls = 0
      director.transport = { request in
        calls += 1
        let name: String, args: Object
        switch calls {
        case 1: name = "list_tracks"; args = [:]
        case 2: name = "start_opening"; args = ["id":"a","next_id":"b"]
        case 3:
          let body = try #require(JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
          let inputs = try #require(body["input"] as? [Object])
          let raw = try #require(inputs.compactMap { $0["output"] as? String }.last)
          let timing = try #require(try decode(raw)["next_start"] as? Object)
          #expect(timing["opening_reservation"] != nil)
          if fails { throw PlayerIssue("Failed after opening") }
          name = "reply"; args = ["message":"Enjoy the set."]
        case 4:
          // One queued track triggers the normal refill in a new turn.
          let next = try decode(await output.performance(.nextStart,seek:nil,origin:nil))
          #expect(next["opening_reservation"] == nil)
          name = "reply"; args = ["message":"Queue checked."]
        default: throw PlayerIssue("Unexpected call")
        }
        let call: Object = ["type":"function_call","name":name,"arguments":try Director.json(args),"call_id":"pair-\(calls)"]
        return (try JSONSerialization.data(withJSONObject:["output":[call]]),
                HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
      }
      let station = Station(defaults:defaults,output:output,directorFactory:{ director })
      station.catalog = Catalog(Array(songs.values))
      station.send("Play a set")
      try await fixture.waitFor { !station.working && station.work.history.contains { $0.kind == .refill } }
      #expect(calls == 4)
      let request = try #require(station.work.history.first { $0.kind == .listener })
      #expect((request.outcome == "Request failed") == fails)
      let status = try decode(await output.performance(.status,seek:nil,origin:station.audio.head.playID))
      #expect((status["next_start"] as? Object)?["opening_reservation"] == nil)
      #expect(status["order"] as? [String] == ["a","b"])
      #expect(station.audio.playing)
      station.stopDJ()
    }
  }

  @Test @MainActor func reservedPairCanBeRehearsedAndArmedBeforeAutomaticPlayback() async throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try fixture.library(), a = try MixDeck(songs["a"]!)
    let output = RouteFixture([RouteFixture.local]).output()
    defer { output.setPlaying(false) }
    var state = OutputState()
    output.onChange = { state = $0 }
    output.setMixPoints(true)
    output.enqueue([a.song,songs["b"]!],replace:true,start:true,prepared:a,reserveOpening:true)
    try await fixture.waitFor { state.head.incoming?.id == "b" && state.mixPoints == .reservedOpening }
    let status = try decode(await output.performance(.status,seek:nil,origin:a.playID))
    let start = try #require(status["next_start"] as? Object)
    let hold = try #require(start["opening_reservation"] as? Object)
    let remaining = try #require(hold["seconds_left"] as? Double)
    let deadline = try #require(hold["deadline_seconds"] as? Double)
    let rendered = try #require(status["producer_seconds"] as? Double)
    #expect(hold["next_id"] as? String == "b")
    #expect(abs(deadline - remaining - rendered) < 0.001)
    #expect(deadline <= 10 && remaining > 0)
    output.finishOpening(UUID())
    let invalid = try DeckPassage.resolve("wrong",.init(parts:link("a","c",cue:4)),songs:songs)
    let rejected = await output.performance(.arm(try PassagePlayer(invalid)),seek:nil,origin:a.playID)
    #expect(rejected.hasPrefix("Rejected"))
    let after = try decode(await output.performance(.nextStart,seek:nil,origin:a.playID))
    #expect(after["opening_reservation"] != nil)
    #expect(state.head.schedule == nil && state.head.mix.isEmpty)
    let score = try DeckPassage.resolve("first",.init(parts:link("a","b",cue:4)),songs:songs)
    let result = await output.performance(.arm(try PassagePlayer(score)),seek:nil,origin:a.playID)
    #expect(result.hasPrefix("Scheduled"))
    output.finishOpening(a.playID)
    let committed = try decode(await output.performance(.nextStart,seek:nil,origin:a.playID))
    #expect(committed["opening_reservation"] == nil)
    try await fixture.waitFor { state.head.passage && state.head.playID == a.playID }
    #expect(state.head.schedule == nil && state.mixPoints != .reservedOpening)
    try await fixture.waitFor { state.head.song?.id == "b" }
  }

  @Test @MainActor func stalledTurnFallsBackWithoutAnotherModelResponse() async throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let a = try MixDeck(fixture.tone("a",100)), b = try fixture.tone("b",700)
    let output = RouteFixture([RouteFixture.local]).output()
    defer { output.setPlaying(false) }
    var state = OutputState(), held = false, gap = false
    output.onChange = {
      if $0.mixPoints == .reservedOpening { held = true }
      if held && (!$0.playing || $0.head.song == nil) { gap = true }
      state = $0
    }
    output.setMixPoints(true)
    output.enqueue([a.song,b],replace:true,start:true,prepared:a,reserveOpening:true)
    try await fixture.waitFor { held }
    try await fixture.waitFor { !state.head.mix.isEmpty }
    #expect(state.head.position >= 9.9)
    #expect(state.mixPoints != .reservedOpening)
    try await fixture.waitFor { state.head.song?.id == b.id }
    #expect(!gap && state.message == nil)
  }

  @Test @MainActor func openingHoldDoesNotFollowASeekSkipOrReplacement() async throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try fixture.library()
    for change in ["seek","skip","replace","finish"] {
      let output = RouteFixture([RouteFixture.local]).output(), a = try MixDeck(songs["a"]!)
      defer { output.setPlaying(false) }
      output.setMixPoints(true)
      output.enqueue([a.song,songs["b"]!],replace:true,prepared:a,reserveOpening:true)
      let before = try decode(await output.performance(.nextStart,seek:nil,origin:a.playID))
      #expect(before["opening_reservation"] != nil)
      switch change {
      case "seek": output.seek(to:1,trackID:"a",token:UUID())
      case "skip": output.next()
      case "replace": output.enqueue([songs["c"]!],replace:true)
      default: output.finishOpening(a.playID)
      }
      let status = try decode(await output.performance(.status,seek:nil,origin:a.playID))
      #expect((status["next_start"] as? Object)?["opening_reservation"] == nil)
      #expect(status["order"] as? [String] == ["a", change == "replace" ? "c" : "b"])
    }
  }

  @Test @MainActor func openingPairIsEligibleAndStillEditable() async throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try fixture.library()
    var starts = [[String]]()
    @MainActor final class Clock { var seconds: Double? = 128 }
    let clock = Clock()
    let turn = DJTurn(messages:[],playing:false,deckControl:{ _ in
      guard let seconds = clock.seconds else { return "{}" }
      return #"{"opening_reservation":{"deadline_seconds":130,"seconds_left":\#(seconds)}}"#
    },startOpening:{ queue,players in
      #expect(players.isEmpty)
      starts.append(queue.map(\.id))
      return Playhead(song:queue.first)
    })
    let director = Director(provider:.openAI,model:"offline",key:"fixture",web:false)
    let session = SelectionSession(director:director,catalog:Catalog(Array(songs.values)),history:[],current:nil,
      excluded:["c"],recent:[],playback:Playhead(),queued:[],listenerTurn:true,clipSeconds:0,
      mixPoints:true,placement:.idle,dj:turn)
    session.seen = ["a","b","c"]
    for bad in ["a","c","d","missing"] {
      _ = try await session.startOpening(["id":"a","next_id":bad],hasSelection:false)
      #expect(starts.isEmpty && !session.opened)
    }
    let result = try decode(await session.startOpening(["id":"a","next_id":"b"],hasSelection:false))
    #expect(result["queued"] as? [String] == ["b"])
    let timing = try #require(result["next_start"] as? Object)
    #expect((timing["opening_reservation"] as? Object)?["seconds_left"] as? Double == 128)
    #expect(try await session.openingUpdate() == nil)
    clock.seconds = 64
    #expect(try await session.openingUpdate()?.contains("seconds_left") == true)
    clock.seconds = nil
    #expect(try await session.openingUpdate()?.contains("ended") == true)
    #expect(try await session.openingUpdate() == nil)
    #expect(starts == [["a","b"]] && session.queued.map(\.id) == ["b"])
    #expect(session.activeByID["b"]?.id == "b")
    #expect(session.onDeck == ["a","b"])
  }
}
