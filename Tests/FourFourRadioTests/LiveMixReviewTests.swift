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
