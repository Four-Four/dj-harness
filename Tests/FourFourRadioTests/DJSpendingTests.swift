import AVFoundation
import Testing
@testable import FourFourRadio

@MainActor struct DJSpendingTests {
  let model = "gpt-6.3-astra"
  let domain = "hourly-dj-" + UUID().uuidString
  private func store() throws -> UserDefaults { try #require(UserDefaults(suiteName: domain)) }
  private func makeUsage(_ tokens: Int, output: Int = 0, searches: Int = 0) -> DescriptionUsage {
    let result: Object = ["usage":["input_tokens":tokens, "output_tokens":output] as Object,
                          "output":Array(repeating:["type":"web_search_call"], count: searches)]
    var usage = DescriptionUsage(director: Director(provider:.openAI, model:model, key:"fixture", web:false),
                                 response:result, tracks:0)
    usage.includeSearches(result)
    return usage
  }

  @Test func chatBreakdownKeepsCacheAndPartialCostsAcrossRelaunch() throws {
    let defaults = try store()
    defer { defaults.removePersistentDomain(forName:domain) }
    let work = DJWorkLog(defaults)
    let sink = work.begin(.refill,purpose:"test") { _ in }
    var result = DirectorMessage(1,"App","Tool","detail")
    result.delivery = .init(tool:"inspect_region",bytes:1300,original:5000)
    sink(result)
    let usage = DescriptionUsage(director:Director(provider:.openAI,model:model,key:"fixture",web:false),
      response:["usage":["input_tokens":10000,"output_tokens":1000,
        "input_tokens_details":["cached_tokens":7000,"cache_write_tokens":2000]] as Object],tracks:0)
    sink(DirectorMessage(1,"App","Usage","",usage:usage))
    sink(DirectorMessage(2,"App","Usage","",usage:DescriptionUsage(director:
      Director(provider:.openAI,model:"unknown",key:"fixture",web:false),tracks:0,tokens:nil)))
    work.finish()
    let restored = DJWorkLog(defaults)
    #expect(restored.usage.unpriced == 1 && restored.usage.replies == 2)
    #expect(restored.usage.shortened == 3700 && restored.usage.results == 1300)
    #expect(abs(restored.usage.readUSD - 0.0028) < 0.000001 && restored.usage.writeUSD == 0.02)
    #expect(abs(restored.usage.estimate - 0.0708) < 0.000001)
    restored.newChat()
    #expect(DJWorkLog(defaults).usage.replies == 0 && restored.history.count == 1)
  }

  @Test func costPerPlayedHourIgnoresUnmeasuredHistoryAndCountsPlanning() throws {
    let defaults = try store()
    defer { defaults.removePersistentDomain(forName:domain) }
    var prior = DJWorkLog.Usage()
    prior.replies = 8
    prior.estimate = 9
    defaults.set(try JSONEncoder().encode(prior),forKey:"djChatUsage.v1")
    let work = DJWorkLog(defaults)
    let sink = work.begin(.listener,purpose:"Opening") { _ in }
    let planning = makeUsage(10000,output:1000)
    sink(DirectorMessage(1,"App","Usage","",usage:planning))
    work.finish()
    #expect(work.usage.playback?.hourly == nil)
    work.presented(48000*59)
    #expect(work.usage.playback?.hourly == nil)
    work.presented(48000)
    work.flushPlayback()
    let restored = DJWorkLog(defaults)
    let hourly = try #require(restored.usage.playback?.hourly)
    let amount = try #require(planning.estimatedUSD)
    #expect(abs(hourly - amount*60) < 0.000001 && restored.usage.estimate > 9)
    let second = restored.begin(.research,purpose:"unpriced") { _ in }
    second(DirectorMessage(2,"App","Usage","",usage:DescriptionUsage(director:
      Director(provider:.openAI,model:"unknown",key:"fixture",web:false),tracks:0,tokens:nil)))
    #expect(restored.usage.playback?.hourly == nil)
    restored.presented(3456)
    restored.newChat()
    restored.flushPlayback()
    #expect(restored.usage.playback == nil && DJWorkLog(defaults).usage.playback == nil)
  }

  @Test func firstOutputRequiresTheOpeningPlayAndCanArriveAfterTheDecision() throws {
    let defaults = try store()
    defer { defaults.removePersistentDomain(forName:domain) }
    let work = DJWorkLog(defaults), id = UUID()
    _ = work.begin(.listener,purpose:"Set") { _ in }
    let director = Director(provider:.openAI,model:model,key:"fixture",web:false)
    work.startOpening(.init(director),memory:nil,starts:[])
    work.expectOpening("a",play:id)
    let start = try #require(work.current?.started)
    work.finish(Selection(ids:["a"],reason:"",notes:"",sources:[]))
    _ = work.begin(.refill,purpose:"Later") { _ in }
    work.firstOutput(UUID(),track:"a",at:start.addingTimeInterval(1))
    #expect(work.history.first?.firstOutputSeconds == nil)
    work.firstOutput(id,track:"a",at:start.addingTimeInterval(2))
    work.firstOutput(id,track:"a",at:start.addingTimeInterval(3))
    let prior = try #require(DJWorkLog(defaults).history.first)
    #expect(prior.firstOutputSeconds == 2 && prior.planSeconds != nil)
    #expect(work.current?.firstOutputSeconds == nil)
  }

  @Test func rollingHourKeepsDebitsAcrossResetsAndReleasesThemIndividually() throws {
    let defaults = try store()
    defer { defaults.removePersistentDomain(forName: domain) }
    var clock = Date(timeIntervalSince1970: 500000)
    let ledger = DJSpending(defaults, clock: { clock })
    ledger.configure(.openAI,model,.apiKey)
    #expect(ledger.policy.limit == 2 && ledger.available == 2 && ledger.mayStart)
    let initial = try ledger.reserve(inputBytes: 3000, audioSeconds: 0, web:true, provider:.openAI, model:model)
    #expect(ledger.spent > 0)
    ledger.settle(initial.id, usage: makeUsage(100_000, output: 1000, searches: 2))
    #expect(abs(ledger.spent - 0.86) < 0.00001)
    // An oversized catalogue page must not prevent a smaller listener request.
    #expect(throws: DJSpending.Exhausted.self) {
      try ledger.reserve(inputBytes: 600_000, audioSeconds: 0, web:false, provider:.openAI, model:model)
    }
    #expect(ledger.mayStart && abs(ledger.spent - 0.86) < 0.00001)
    clock.addTimeInterval(300)
    let second = try ledger.reserve(inputBytes: 3000, audioSeconds: 10, web:false, provider:.openAI, model:model)
    ledger.settle(second.id, usage: makeUsage(140_000))
    #expect(abs(ledger.spent - 1.98) < 0.00001)
    #expect(throws: DJSpending.Exhausted.self) {
      try ledger.reserve(inputBytes: 3000, audioSeconds: 0, web:true, provider:.openAI, model:model)
    }
    #expect(!ledger.mayStart)
    ledger.set(.radio)
    let restored = DJSpending(defaults, clock: { clock })
    restored.configure(.openAI,model,.apiKey)
    #expect(!restored.mayStart && restored.policy == .radio)
    clock.addTimeInterval(3300)
    restored.refresh()
    #expect(abs(restored.spent - 1.12) < 0.00001)
    restored.set(.discovery)
    #expect(abs(restored.available - 0.88) < 0.00001)
    clock.addTimeInterval(300)
    restored.refresh()
    #expect(restored.available == 2 && restored.mayStart)
  }

  @Test func raisingTheHourlyLimitKeepsExistingCharges() throws {
    let defaults = try store()
    defer { defaults.removePersistentDomain(forName:domain) }
    let ledger = DJSpending(defaults)
    ledger.configure(.openAI, model, .apiKey)
    let dollar = makeUsage(125_000)
    for amount in [10.0, 20.0, 30.0] {
      let policy = try #require(DJSpending.Policy.allCases.first { $0.limit == amount })
      ledger.set(policy)
      #expect(policy.label == DJSpending.usd(amount) + " / hour")
      #expect(ledger.available == 10 && ledger.mayStart)
      for _ in 0..<10 {
        let request = try ledger.reserve(inputBytes:3000, audioSeconds:0, web:false, provider:.openAI, model:model)
        ledger.settle(request.id, usage:dollar)
      }
      let restored = DJSpending(defaults)
      restored.configure(.openAI, model, .apiKey)
      #expect(restored.policy == policy && restored.spent == amount && !restored.mayStart)
      #expect(throws: DJSpending.Exhausted.self) {
        try restored.reserve(inputBytes:3000, audioSeconds:0, web:false, provider:.openAI, model:model)
      }
    }
  }

  @Test func noUnknownRefundAndNoAutomaticPlanCharges() async throws {
    let defaults = try store()
    defer { defaults.removePersistentDomain(forName: domain) }
    let ledger = DJSpending(defaults)
    ledger.configure(.openAI,model,.account)
    #expect(!ledger.metered)
    ledger.configure(.openAI,"custom",.apiKey)
    #expect(!ledger.metered)
    ledger.configure(.openAI,model,.apiKey)
    var director = Director(provider:.openAI, model:model, key:"fixture", web:false)
    var calls = 0
    director.transport = { _ in calls += 1; throw URLError(.timedOut) }
    do { _ = try await director.request([:], spending:ledger) } catch let e as URLError { #expect(e.code == .timedOut) }
    let held = ledger.spent
    #expect(held > 0)
    ledger.set(.local)
    do {
      _ = try await director.request([:], spending:ledger)
      Issue.record("Local mode dispatched a model request.")
    } catch is DJSpending.Exhausted {}
    #expect(calls == 1 && ledger.spent == held)
  }

  @Test func trackPlanAndResearchShareTheSameBudgetAndUseCompactContext() async throws {
    let defaults = try store()
    defer { defaults.removePersistentDomain(forName: domain) }
    let ledger = DJSpending(defaults)
    ledger.configure(.openAI,model,.apiKey)
    let records = (0..<40).map { i in
      Song(id:"id-\(i)",title:"Record \(i)",artist:"Artist \(i)",genre:"House",bpm:125,
           duration:360,playlists:["Do not repeat this playlist \(i)"],url:URL(fileURLWithPath:#filePath))
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
    defer { try? FileManager.default.removeItem(at:root) }
    let db = root.appendingPathComponent("library.sqlite")
    let library = Catalog(records, memoryURL:db)
    let memory = try MusicMemory(db)
    try memory.recordMix(from:"id-0",to:"id-1",style:"Phrase mix",finish:187)
    try memory.recordMix(from:"id-0",to:"id-1",style:"Phrase mix",finish:234)
    #expect(try memory.pastMixes(from:"id-1",to:"id-0").isEmpty)
    var director = Director(provider:.openAI, model:model,key:"test",web:true)
    var count = 0
    director.transport = { request in
      let raw = try #require(request.httpBody)
      let body = try #require(try JSONSerialization.jsonObject(with: raw) as? Object)
      let inputs = try #require(body["input"] as? [Object])
      let context = try AstraPayload.station(inputs)
      let budget = try #require(context["dj_budget"] as? Object)
      let previous = try #require((context["previously_played_transitions"] as? [Object])?.first)
      #expect(previous["plays"] as? Int == 2)
      #expect((context["library"] as? Object)?["metadata_vocabulary"] == nil)
      #expect(!String(decoding:raw, as:UTF8.self).contains("Do not repeat this playlist"))
      #expect(body["max_output_tokens"] as? Int != nil)
      let name: String, args: Object
      count += 1
      switch count {
      case 1:
        #expect(budget["remaining_usd"] as? Double == 2)
        print("Compact DJ opening bytes", raw.count, "tools", try Director.json(body["tools"]!).utf8.count)
        name = "list_tracks"
        args = ["limit":40]
      case 2:
        #expect(try Director.json(inputs).contains("DJ budget USD left 1.9880"))
        name = "choose_tracks"
        args = ["ids":records[1...15].map(\.id), "mix_intents":records[1...15].map { ["id":$0.id,"exit_before":280] as Object }]
      case 3:
        #expect(abs((budget["remaining_usd"] as? Double ?? 0) - 1.976) < 0.00001)
        #expect(context["trigger"] as? String == "scheduled visit")
        name = "reply"
        args = ["activity":"Saved the transition."]
      default: throw PlayerIssue("Unexpected extra turn")
      }
      let block: Object = ["type":"function_call","name":name,"call_id":UUID().uuidString,"arguments":try Director.json(args)]
      let response: Object = ["output":[block], "usage":["input_tokens":1000,"output_tokens":100]]
      return (try JSONSerialization.data(withJSONObject:response),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let pick = try await director.select(catalog:library,instructions:[],notes:"",history:[],current:records[0],
      excluded:["id-0"],listenerTurn:false,clipSeconds:30,mixPoints:true,
      dj:DJTurn(messages:[],playing:true,canSchedule:true,spending:ledger))
    #expect(pick.ids == records[1...15].map(\.id) && pick.mixIntents.count == 15)
    let visit = try await director.select(catalog:library,instructions:[],notes:"",history:[],current:records[0],
      excluded:["id-0"],listenerTurn:false,clipSeconds:30,mixPoints:true,
      dj:DJTurn(messages:[],playing:true,followUp:.ongoing,canSchedule:true,spending:ledger))
    #expect(visit.replyOnly && count == 3 && abs(ledger.spent - 0.036) < 0.00001)
  }

  @Test(arguments:[2.0, 10.0, 20.0, 30.0])
  func hourlyMessagesIgnoreTheManualRequestCount(amount: Double) async throws {
    let defaults = try store()
    defer { defaults.removePersistentDomain(forName:domain) }
    let ledger = DJSpending(defaults)
    ledger.configure(.openAI,model,.apiKey)
    ledger.set(try #require(DJSpending.Policy.allCases.first { $0.limit == amount }))
    var director = Director(provider:.openAI,model:model,key:"fixture",web:false)
    let music = Catalog([Song(id:"test",title:"Music",url:URL(fileURLWithPath:#filePath))])
    var count = 0
    director.transport = { request in
      count += 1
      let body = try #require(try JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let context = try AstraPayload.station(try #require(body["input"] as? [Object]))
      let budget = try #require(context["dj_budget"] as? Object)
      #expect(context["requests_available"] == nil && budget["rolling_hour_usd"] as? Double == amount)
      if count == 1 { #expect(budget["remaining_usd"] as? Double == amount) }
      let tool = count < 3 ? "list_tracks" : "reply"
      let args: Object = count < 3 ? ["offset":count - 1] : ["text":"Finished."]
      let block: Object = ["type":"function_call","name":tool,"call_id":"q\(count)","arguments":try Director.json(args)]
      let response: Object = ["output":[block],"usage":["input_tokens":1000,"output_tokens":100]]
      return (try JSONSerialization.data(withJSONObject:response),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let selection = try await director.select(catalog:music,instructions:["What is playing?"],notes:"",history:[],
      current:nil,excluded:[],listenerTurn:true,dj:DJTurn(messages:[],playing:true,requestLimit:2,spending:ledger))
    #expect(selection.replyOnly && count == 3)
    #expect(abs(ledger.spent - 0.036) < 0.00001)
  }

  @Test func keepAuditionEvidenceForExactOrderWithoutCreatingAnEndorsement() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
    defer { try? FileManager.default.removeItem(at:root) }
    let memory = try MusicMemory(root.appendingPathComponent("library.sqlite"))
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity:48_000))
    buffer.frameLength = 48_000
    buffer.floatChannelData![0].initialize(repeating:0.2, count:48_000)
    let part = try AudioComparison.encode(buffer, seconds:1)
    let clip = AudioComparison.Passage(label:"audition",display:"a to b",seconds:1,part:part,
                                       trackIDs:["a","b"],evidence:"out 123 in 19")
    let batch = try AudioComparison.Batch([clip],turn:3)
    let args: Object = ["clip_reports":["c3_1":"The basses overlap.", "c3_2":"Invented"]]
    let blocks: [Object] = [["type":"function_call","arguments":try Director.json(args)]]
    for _ in 0..<2 { try batch.remember(blocks,in:memory) }
    #expect(try memory.count() == 1 && memory.connectionNotes().isEmpty)
    let saved = try memory.playbackNotes(tracks:["a","b"],scope:.queue)
    #expect(saved.recordings.first?.text == "The basses overlap.")
    #expect(saved.recordings.first?.source.contains("out 123 in 19") == true)
    #expect(try memory.playbackNotes(tracks:["b","a"],scope:.queue).recordings.isEmpty)
  }
}
