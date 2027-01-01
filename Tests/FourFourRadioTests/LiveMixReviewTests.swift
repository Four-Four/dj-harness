// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

struct LiveMixReviewTests {
  private let fx = PassageTests()
  private let bank = RadioSampleBank()
  private var monitor: MixMonitor { bank.recent.monitor }

  // Both tracks are present for the whole window. Only the lead changes.
  private func play(_ song: Song, level: Float, seconds: Int = 2) throws {
    var head = Playhead(song:song,bpm:120)
    head.sourceIDs = ["a","b"]
    let buffer = try RecentMixTests().tone(level)
    for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![1][i] = level }
    for _ in 0..<(2*seconds) { bank.recent.append(buffer,head:head) }
  }

  @Test func trackBodyAndHandoffHaveSeparateLayerHistory() throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library()
    typealias Part = PassageDraft.Part
    let score = try DeckPassage.resolve("layer",.init(parts:[
      Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0),
      Part(deck:2,id:"b",start:4,end:12,cue_seconds:1,lead_beat:8),
      Part(deck:3,id:"c",start:2,end:6,cue_seconds:1,loop_beats:2)
    ]),songs:songs)
    let player = try PassagePlayer(score)
    let recent = bank.recent
    let buffer = try PerformanceWindow.buffer(frames:4096)
    while player.frame < player.total {
      let offset = player.frame, lead = player.leadIndex
      var head = Playhead(song:player.lead.song,bpm:score.bpm)
      try player.render(buffer)
      head.decks = player.monitor(from:offset,leader:lead)
      if offset == 0 { #expect(recent.recentLayers.isEmpty) }
      recent.append(buffer,head:head,score:score)
    }
    let history = recent.recentLayers
    try #require(history.count == 2)
    #expect(history[0]["lead"] as? String == "a" && history[0]["played_s"] as? Double == 4)
    #expect(history[0]["overlap_s"] as? Double == 2)
    #expect(history[0]["layer_s"] as? Double == 2)
    #expect(history[0]["layer_outside_overlap_s"] as? Double == 1)
    #expect(history[0]["loop_s"] as? Double == 2)
    #expect(history[0]["longest_untouched_s"] as? Double == 1)
    #expect(history[1]["lead"] as? String == "b" && history[1]["layer_s"] as? Double == 0)
    recent.interrupt()
    #expect(recent.recentLayers.isEmpty)
  }

  @Test func separateStemControlsCountOnlyPresentedChangesOncePerLane() throws {
    let mix = bank.recent, buffer = try RecentMixTests().tone(0.1)
    var head = Playhead(song:Song(id:"a",title:"A",url:fx.root),bpm:120)
    mix.append(buffer,head:head)
    var lead = DeckMonitor.Channel(id:1,title:"A",artist:"",role:.lead,stemLevels:.init(),
                                   seconds:0,bands:.one,peak:0.5)
    var layer = DeckMonitor.Channel(id:3,title:"B",artist:"",role:.layer,stem:"drums",
                                    seconds:0,bands:.one,peak:0)
    layer.filter = 0.4
    func add() {
      head.decks = DeckMonitor(channels:[lead,layer],name:"test",beat:0,beats:8,remaining:4)
      mix.append(buffer,head:head)
    }
    add()
    #expect(mix.recentLayers[0]["stem_moves_s"] == nil)
    #expect(mix.recentLayers[0]["fx_s"] == nil)
    lead.stemLevels?.gains.x = 0
    lead.stemLevels?.room.z = 0.3
    add()
    lead.stemLevels?.gains.y = 0.3
    layer.peak = 0.1
    add()
    let row = mix.recentLayers[0]
    #expect(row["longest_untouched_s"] as? Double == 1)
    #expect(row["untouched_s"] as? Double == 1)
    #expect(row["isolated_stem_s"] as? Double == 0.5)
    #expect(row["fx_s"] as? Double == 1)
    #expect(row["stem_moves_s"] as? [String:Double] == ["drums":1,"bass":0.5,"vocals":1])
  }

  @Test func samplerIsOneChannelAndIdlePartsAreExcluded() throws {
    let recent = bank.recent
    let buffer = try RecentMixTests().tone(0.1)
    func channel(_ id: Int, _ role: DeckMonitor.Channel.Role) -> DeckMonitor.Channel {
      .init(id:id,title:"Track",artist:"Test",role:role,seconds:0,bands:.one,peak:0.25)
    }
    var pad = channel(5,.layer)
    pad.otherPads = [channel(5,.layer)]
    var tail = channel(4,.layer)
    tail.state = .finished
    tail.hasReturns = true
    var head = Playhead(song:Song(id:"a",title:"A",url:fx.root),bpm:120)
    head.decks = DeckMonitor(channels:[channel(1,.lead),pad,tail],name:"Test",beat:0,beats:8,remaining:4)
    recent.append(buffer,head:head)
    head.decks?.channels[1].summedPeak = 0
    recent.append(buffer,head:head)
    head.decks?.channels[1].state = .waiting(0.1)
    head.decks?.channels[1].summedPeak = 1
    recent.append(buffer,head:head)
    let row = try #require(recent.recentLayers.first)
    #expect(row["played_s"] as? Double == 1.5 && row["sampler_s"] as? Double == 0.5)
    #expect(row["layer_s"] as? Double == 0.5 && row["overlap_s"] as? Double == 0)
    for id in ["b","c","d"] { try play(Song(id:id,title:id,url:fx.root),level:0.2,seconds:1) }
    #expect(recent.recentLayers.compactMap { $0["lead"] as? String } == ["b","c","d"])
    recent.clear()
    #expect(recent.recentLayers.isEmpty)
  }

  @Test @MainActor func keepsActualHandoffEvenWithoutWarningsAndHonorsAllowance() async throws {
    let a = Song(id:"a",title:"Outgoing",url:fx.root), b = Song(id:"b",title:"Incoming",url:fx.root)
    try play(a,level:0.1)
    try play(b,level:0.2)
    try await fx.waitFor { !monitor.recent.isEmpty }
    #expect(monitor.recent.first?.cues.isEmpty == true)
    let studio = PassageStudio(bank:bank), library = Catalog([a,b])
    let (json,attachment) = try await studio.performanceReview([:],library:library,allowance:0,takes:[:])
    let listing = try #require(JSONSerialization.jsonObject(with:Data(json.utf8)) as? Object)
    let rows = try #require(listing["recent_handoffs"] as? [Object])
    #expect(rows.count == 1 && attachment == nil)
    let row = try #require(rows.first)
    #expect(row["from"] as? String == "a" && row["to"] as? String == "b" && row["switch_s"] as? Double == 2)
    let key = try #require(row["evidence_id"] as? String)
    let id = try #require(UUID(uuidString:key))
    try play(b,level:0.2,seconds:68)
    #expect(throws:PlayerIssue.self) { try bank.recent.review(start:0,seconds:4) }
    let actual = try #require(monitor.clip(id))
    #expect(actual.pcm.frameLength == 192000)
    let samples = try #require(actual.pcm.floatChannelData?[0])
    #expect(samples[95999] == 0.1 && samples[96000] == 0.2)
    let args: Object = ["evidence_id":key,"listen":true]
    await #expect(throws:PlayerIssue.self) {
      try await studio.performanceReview(args,library:library,allowance:3,takes:[:])
    }
    let (report,clip) = try await studio.performanceReview(args,library:library,allowance:4,takes:[:])
    let result = try #require(JSONSerialization.jsonObject(with:Data(report.utf8)) as? Object)
    let changes = try #require(result["controls"] as? [Object])
    #expect(changes.compactMap { $0["lead"] as? String } == ["a","b"])
    let heard = try #require(clip)
    #expect(heard.seconds == 4 && heard.trackIDs == ["a","b"])
    var audition = heard
    audition.origin = .source
    let batch = try AudioComparison.Batch([audition,heard],turn:3)
    let block: Object = ["type":"function_call","arguments":try Director.json(["clip_reports":["c3_1":"Draft only","c2_2":"Older batch"]])]
    batch.reportHandoffs([block],to:monitor)
    #expect(monitor.observations.isEmpty)
    bank.recent.interrupt()
    monitor.reviewed(id,observation:"Late report")
    #expect(monitor.clip(id) == nil && monitor.observations.isEmpty && monitor.offerLatest() == nil)
  }

  @Test @MainActor func keepsThreeAndIgnoresProtectedAndDiscontinuousWindows() async throws {
    let a = Song(id:"a",title:"Outgoing",url:fx.root), b = Song(id:"b",title:"Incoming",url:fx.root)
    try play(a,level:0.1)
    var first: UUID?
    for (i,next) in [b,a,b,a].enumerated() {
      try play(next,level:0.1)
      try await fx.waitFor { monitor.recent.last?.start == Double(2*i) }
      if first == nil { first = monitor.recent.last?.clipID }
    }
    let expired = try #require(first)
    #expect(monitor.recentHandoffs.count == 3 && monitor.clip(expired) == nil)
    #expect(monitor.recent.first?.clipID == nil)
    bank.recent.clear()
    try play(a,level:0.1)
    bank.recent.interrupt()
    try play(b,level:0.1)
    #expect(throws:PlayerIssue.self) { try bank.recent.review(start:nil,seconds:4) }
    var protected = a
    protected.mixIntent.protected = [0..<5]
    try play(protected,level:0.2)
    #expect(throws:PlayerIssue.self) { try bank.recent.review(start:nil,seconds:4) }
    #expect(monitor.recentHandoffs.isEmpty)
  }

  @Test @MainActor func optionalListenDuringPlanningAndCarryReportIntoNextTurn() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let a = try fx.tone("a",220), b = try fx.tone("b",330)
    let url = fx.root.appendingPathComponent("memory.sqlite")
    let library = Catalog([a,b],memoryURL:url)
    try play(a,level:0.1)
    try play(b,level:0.2)
    try await fx.waitFor { !monitor.recentHandoffs.isEmpty }
    let key = try #require(monitor.recentHandoffs.last?["evidence_id"] as? String)
    let observation = "The incoming bass covered the first snare. Try a later entry."
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var step = 0
    director.transport = { request in
      step += 1
      let data = try #require(request.httpBody)
      let body = try #require(JSONSerialization.jsonObject(with:data) as? Object)
      let input = try #require(body["input"] as? [Object])
      let status = try AstraPayload.station(input)
      let parts = input.flatMap { $0["content"] as? [Object] ?? [] }
      let audio = parts.filter { $0["type"] as? String == "input_audio" }
      let updates = input.compactMap { $0["content"] as? String }.filter { $0.contains("Actual handoff available") }
      var tool = "reply", args: Object = ["message":"OK"]
      switch step {
      case 1,2:
        #expect(updates.isEmpty && audio.isEmpty)
      case 3:
        let brief = try AstraPayload.developer(body)
        #expect(brief.contains("Skip routine checks") && brief.contains("next relevant mix"))
        #expect(updates.count == 1 && updates.first?.contains(key) == true && audio.isEmpty)
        tool = "review_performance"
        args = ["evidence_id":key,"listen":true]
      case 4:
        #expect(updates.count == 1 && audio.count == 1)
        #expect(parts.contains { ($0["text"] as? String)?.contains("c2_1 · Presented master") == true })
        args["clip_reports"] = ["c2_1":observation,"c2_2":"Unrelated report"]
      case 5:
        #expect(updates.isEmpty && audio.isEmpty)
        let notes = try #require(status["recent_mix_observations"] as? [Object])
        #expect(notes.count == 1 && notes.first?["observation"] as? String == observation)
      default: Issue.record("Unexpected extra model request")
      }
      let call: Object = ["type":"function_call","name":tool,"call_id":"t\(step)","arguments":try Director.json(args)]
      return (try JSONSerialization.data(withJSONObject:["output":[call]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    for (playing,seconds) in [(false,4),(true,3),(true,4),(true,4)] {
      _ = try await director.select(catalog:library,instructions:["Check the mix"],notes:"",history:["a"],
        current:b,excluded:[],queued:[a],listenerTurn:!playing,clipSeconds:seconds,mixPoints:true,
        dj:DJTurn(messages:[],playing:playing,sampleBank:bank))
    }
    #expect(step == 5)
    let note = try #require(MusicMemory(url).recall(query:"presented").first)
    #expect(note.tags.contains("presented") && !note.tags.contains("audition"))
    #expect(note.text == observation && note.trackIDs == ["a","b"])
  }
}
