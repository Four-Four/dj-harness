import AVFoundation
import Testing
@testable import FourFourRadio

extension PassageTests {
  private func suggestedTime(_ rejection: String, _ key: String) throws -> Double {
    let offset = try #require(rejection.range(of:"next_start ")?.upperBound)
    let raw = Data(rejection[offset...].utf8)
    let fields = try #require(JSONSerialization.jsonObject(with:raw) as? Object)
    return try #require(fields[key] as? Double)
  }

  // The incoming deck enters on beat 1 and takes the lead on beat 4.
  // Measuring from the lead change instead of entry loses three beats.
  private func firstPlan(_ songs: [String:Song]) throws -> DeckPassage {
    try DeckPassage.resolve("first",.init(parts:[
      Part(deck:1,id:"a",start:0,end:5,cue_seconds:1,lead_beat:0),
      Part(deck:2,id:"b",start:1,end:10,cue_seconds:2.4,lead_beat:4)
    ]),songs:songs)
  }

  private func follow(_ songs: [String:Song], _ cue: Double) throws -> DeckPassage {
    try DeckPassage.resolve("follow",.init(parts:[
      Part(deck:2,id:"b",start:0,end:4,cue_seconds:cue,lead_beat:0),
      Part(deck:3,id:"c",start:0,end:6,cue_seconds:1,lead_beat:2)
    ]),songs:songs)
  }

  @Test func recoveryMatchesActualProducerInBothDirections() throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let mix = MixBus()
    let deck = try MixDeck(tone("recover",330))
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    for rate in [0.94,0.96,1.0,1.02,1.06] {
      try mix.start(deck)
      deck.speed = rate
      let estimate = try #require(mix.passageStart)
      let frames = Int(ceil(abs(rate-1)/MixDeck.recoveryStep))
      if frames > 0 {
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:UInt32(frames)))
        try mix.render(into:pcm,holdForPassage:true)
      }
      #expect(abs(deck.speed-1) < 0.000001)
      #expect(abs(deck.position-estimate.ready) * 48000 < 0.01)
    }
  }

  @Test func missedCueAndUnsettledTempoAreRejectedBeforeCommit() throws {
    defer { try? FileManager.default.removeItem(at:root) }
    var songs = try library()
    songs["b"] = try tone("b",700,bpm:125)
    let first = try firstPlan(songs)
    let order = ["a","b","c"].map { songs[$0]! }
    let rack = PassageRack(), deck = try MixDeck(songs["a"]!)
    let info = try #require(first.metadata["next_start"] as? Object)
    #expect(abs(first.continuation.position-6.72) < 0.0001)
    #expect(info["earliest_cue_seconds"] as? Double == 9.12)
    #expect(info["earliest_downbeat_seconds"] as? Double == 9.6)
    let passed = try follow(songs,6.24)
    let settling = try follow(songs,7.2)
    let good = try follow(songs,9.12)
    #expect(throws:PlayerIssue.self) { try rack.validate([settling,first],live:nil,order:order) }
    try rack.validate([good,first],live:nil,order:order)
    #expect(try rack.arm(PassagePlayer(first),order:order,current:deck,busy:false).hasPrefix("Scheduled"))
    #expect(rack.nextStart(nil)?.id == nil)
    let current = PassageStart(deck,at:deck.position,rate:1)
    #expect(rack.nextStart(current)?.id == "b")
    let a = try rack.arm(PassagePlayer(passed),order:order,current:deck,busy:false)
    let b = try rack.arm(PassagePlayer(settling),order:order,current:deck,busy:false)
    #expect(a.hasPrefix("Rejected") && a.contains("passed"))
    #expect(b.hasPrefix("Rejected") && b.contains("settling"))
    #expect(try abs(suggestedTime(a,"earliest_cue_seconds")-9.12) < 1e-10)
    #expect(try abs(suggestedTime(b,"earliest_downbeat_seconds")-9.6) < 1e-10)
    #expect(rack.waiting.count == 1)
    #expect(try rack.arm(PassagePlayer(good),order:order,current:deck,busy:false).hasPrefix("Scheduled"))
    #expect(rack.nextStart(current)?.id == "c")
    #expect(try rack.arm(PassagePlayer(passed),order:order,current:deck,busy:false).hasPrefix("Rejected"))
    #expect(rack.waiting["b"]?.score.first.cue == 9.12)
  }

  @Test func safeGridTimesRespectProtectedMusicAndEndOfRecord() throws {
    defer { try? FileManager.default.removeItem(at:root) }
    var song = try tone("short",350)
    song.mixIntent.protected = [1..<5.1]
    let deck = try MixDeck(song)
    let start = PassageStart(deck,at:2,rate:1)
    #expect(start.info()["earliest_cue_seconds"] as? Double == 5.5)
    #expect(start.info()["earliest_downbeat_seconds"] as? Double == 6.0)
    song.mixIntent.exitBefore = 5.86
    #expect(start.info(for:song)["earliest_cue_seconds"] == nil)
    #expect(PassageStart(deck,at:21.9,rate:1).info()["unavailable"] != nil)
  }

  @Test @MainActor func canArmFromLastLeadAfterNaturalChangeAndPlayFirstSafeBeat() async throws {
    defer { try? FileManager.default.removeItem(at:root) }
    var songs = try library()
    songs["b"] = try tone("b",700,bpm:125)
    let hardware = RouteFixture([RouteFixture.local]), first = try firstPlan(songs)
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState(), receipts = [String](), heard = [String]()
    output.onChange = { state = $0 }
    output.onPerformance = { receipts.append($0) }
    output.onPlayed = { _,song,_ in heard.append(song.id) }
    output.setMixPoints(true)
    let order = ["a","b","c"].map { songs[$0]! }
    output.enqueue(order,replace:true,prepared:try MixDeck(order[0]),passages:[try PassagePlayer(first)])
    try await waitFor { state.head.playID != nil && receipts.contains { $0.hasPrefix("Scheduled first") } }
    let origin = state.head.playID, expected = try #require(state.passageOrigin)
    let status = await output.performance(.status,seek:nil,origin:origin)
    let value = try #require(JSONSerialization.jsonObject(with:Data(status.utf8)) as? Object)
    let next = try #require(value["next_start"] as? Object)
    let cue = try #require(next["earliest_cue_seconds"] as? Double)
    #expect(next["id"] as? String == "b" && cue == 9.12)
    let good = try PassagePlayer(follow(songs,cue))
    let bad = try follow(songs,6.24)
    let rejected = await output.performance(.validate([bad]),seek:nil,origin:origin,expected:expected)
    #expect(rejected.contains("passed"))
    #expect(try abs(suggestedTime(rejected,"earliest_cue_seconds")-9.12) < 1e-10)
    output.setPlaying(true)
    try await waitFor { state.head.song?.id == "b" && state.head.passage }
    let stale = await output.performance(.arm(good),seek:nil,origin:origin)
    #expect(stale.contains("Rejected"))
    let accepted = await output.performance(.arm(good),seek:nil,origin:origin,expected:expected)
    #expect(accepted.hasPrefix("Scheduled"))
    try await waitFor { receipts.contains { $0.hasPrefix("Completed follow") } }
    #expect(heard == ["a","b","c"])
    #expect(!receipts.contains { $0.contains("Cancelled") })
    #expect(receipts.filter { $0.hasPrefix("Started") }.count == 2)
    #expect(hardware.blocks.allSatisfy { $0.1.frameLength > 0 })
    output.next()
    let afterSkip = await output.performance(.validate([bad]),seek:nil,origin:origin,expected:expected)
    #expect(afterSkip.contains("redirected"))
  }
}

extension PassageTests {
  @Test @MainActor func automaticPairCannotConsumeAnArrangementAtSourceZero() async throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let songs = try library(), order = ["a","b","c"].map { songs[$0]! }
    let hardware = RouteFixture([RouteFixture.local]), output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState(), receipts = [String](), heard = [String]()
    output.onChange = { state = $0 }
    output.onPerformance = { receipts.append($0) }
    output.onPlayed = { _,song,_ in heard.append(song.id) }
    output.setMixPoints(true)
    let deck = try MixDeck(order[0])
    try deck.seek(19)
    let run = try PassagePlayer(follow(songs,0))
    output.enqueue(order,replace:true,start:true,prepared:deck,passages:[run])
    try await waitFor { receipts.contains { $0.hasPrefix("Completed follow") || $0.hasPrefix("Cancelled") } }
    #expect(!receipts.contains { $0.hasPrefix("Cancelled") })
    #expect(receipts.contains { $0.hasPrefix("Started follow") })
    #expect(heard == ["a","b","c"])
    #expect(state.head.song?.id == "c")
    let pcm = hardware.blocks.flatMap { values($0.1) }
    // The next file opens asynchronously. Locate the start at the first
    // full block after the old lead's partial handover buffer.
    let blocks = hardware.blocks.map { $0.1 }
    let handoff = try #require(blocks.firstIndex { $0.frameLength < 4096 })
    let first = blocks[...handoff].reduce(0) { $0 + Int($1.frameLength) }
    let expected = values(try PassagePlayer.excerpt(run.score,beat:0,seconds:2))
    try #require(pcm.count >= first+expected.count)
    #expect(first >= Int(1.5*48000))
    let error = expected.indices.map { i in
      let gain = min(1,Float(i+1)/72000)
      return abs(pcm[first+i] - expected[i]*gain)
    }.max()!
    #expect(error < 0.00001)
  }

  @Test func pairLeavesEnoughRoomForRecoveryBeforeAReservedCue() throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let bus = MixBus()
    let out = try MixDeck(tone("slow",150)), inc = try MixDeck(tone("fast",330,bpm:125))
    bus.current = out
    bus.queued = inc
    let cue = 6.72
    try bus.begin(arrivalBy:cue)
    let pair = try #require(bus.plan)
    #expect(pair.matched)
    #expect(pair.releases(by:cue))
    let estimate = try #require(bus.passageStart)
    #expect(estimate.id == "fast" && estimate.ready <= cue)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4096))
    while bus.plan != nil { try bus.render(into:pcm,arrivalBy:cue) }
    #expect(bus.current === inc)
    #expect(abs(inc.position-estimate.position)*48000 < 0.01)
  }

  @Test @MainActor func directorReceivesTheCueAndCanCorrectAnEarlyFinalProposal() async throws {
    defer { try? FileManager.default.removeItem(at:root) }
    var songs = try library()
    songs["b"] = try tone("b",700,bpm:125)
    let order = ["a","b","c"].map { songs[$0]! }
    let hardware = RouteFixture([RouteFixture.local]), output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState(), receipts = [String]()
    output.onChange = { state = $0 }
    output.onPerformance = { receipts.append($0) }
    output.setMixPoints(true)
    output.enqueue(order,replace:true,prepared:try MixDeck(order[0]),passages:[try PassagePlayer(firstPlan(songs))])
    try await waitFor { state.head.playID != nil && receipts.contains { $0.hasPrefix("Scheduled first") } }
    let origin = state.head.playID
    let turn = DJTurn(messages:[],playing:true,deckControl:{ command in
      await output.performance(command,seek:nil,origin:origin)
    })
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var round = 0
    director.transport = { request in
      round += 1
      let data = try #require(request.httpBody)
      let body = try #require(JSONSerialization.jsonObject(with:data) as? Object)
      let input = try #require(body["input"] as? [Object])
      let last = input.compactMap { $0["output"] as? String }.last ?? ""
      let name: String, args: Object
      switch round {
      case 1,3:
        let cue: Double
        if round == 1 {
          let content = input.compactMap { $0["content"] as? String }.joined()
          #expect(content.contains("earliest_cue_seconds") && content.contains("earliest_downbeat_seconds"))
          cue = 7.2
        } else {
          #expect(last.contains("Rejected") && last.contains("settling"))
          cue = try suggestedTime(last,"earliest_cue_seconds")
        }
        let draft = try follow(songs,cue).draft
        let encoded = try JSONEncoder().encode(draft.parts)
        name = "compose_passage"
        args = ["parts":try JSONSerialization.jsonObject(with:encoded)]
      case 2,4:
        let response = try #require(JSONSerialization.jsonObject(with:Data(last.utf8)) as? Object)
        #expect((response["timing_warning"] != nil) == (round == 2))
        #expect((response["next_start"] as? Object)?["id"] as? String == "c")
        let id = try #require(response["passage"] as? String)
        name = "reply"
        args = ["use_passages":[id],"message":"Ready"]
      default: throw PlayerIssue("Unexpected model call")
      }
      let call: Object = ["type":"function_call","name":name,"arguments":try Director.json(args),"call_id":"c-\(round)"]
      return (try JSONSerialization.data(withJSONObject:["output":[call]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let pick = try await director.select(catalog:Catalog(Array(songs.values)),instructions:[],notes:"",history:[],
      current:order[0],excluded:["a"],queued:Array(order.dropFirst()),mixPoints:true,dj:turn)
    #expect(round == 4 && pick.passages.count == 1)
    #expect(pick.passages.first?.score.first.cue == 9.12)
    #expect(receipts.count == 1)
  }
}
