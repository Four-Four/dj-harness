// SPDX-License-Identifier: MIT
import Foundation
import Testing
@testable import FourFourRadio

@MainActor struct DJConnectionTests {
  private func waitFor(_ condition: () -> Bool) async throws {
    for _ in 0..<500 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition())
  }

  private func run(_ director: Director, _ turn: DJTurn) async throws -> Selection {
    try await director.select(catalog: Catalog([]), instructions:["Plan a set"], notes:"",
      history:[], current:nil, excluded:[], dj:turn)
  }

  private static let answer: Object = ["output":[
    ["type":"message","content":[["type":"output_text","text":"Ready."]]] as Object
  ]]

  nonisolated private static func response(_ request: URLRequest, _ object: Object,
                                          status: Int = 200) throws -> (Data, URLResponse) {
    (try JSONSerialization.data(withJSONObject:object),
     HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:nil,headerFields:nil)!)
  }

  @Test(arguments: Provider.allCases)
  func resumesSameRoundWithoutReplayingTool(_ provider: Provider) async throws {
    let connection = DJConnection()
    var posts = [String]()
    let inbox = ListenerInbox { posts.append($0); return true }
    let turn = DJTurn(messages:[], playing:false, requestLimit:2, inbox:inbox, connection:connection)
    var director = Director(provider:provider, model:"fixture", key:"fixture", web:false)
    var bodies = [Data]()
    director.transport = { request in
      bodies.append(request.httpBody!)
      switch bodies.count {
      case 1:
        let args = ["message":"Preparing the opening."]
        let call: Object = ["type":"function_call","name":"post_chat","call_id":"posted","arguments":try Director.json(args)]
        let signed: [Object] = [["type":"thinking","thinking":"private","signature":"signed"],
                                ["type":"tool_use","name":"post_chat","id":"posted","input":args]]
        return try Self.response(request,provider == .openAI ? ["output":[call]] : ["content":signed])
      case 2: throw URLError(.networkConnectionLost)
      case 3:
        let message: Object = ["content":[["type":"text","text":"Ready."]]]
        return try Self.response(request,provider == .openAI ? Self.answer : message)
      default: throw PlayerIssue("Unexpected retry")
      }
    }
    let job = Task { try await run(director,turn) }
    defer { job.cancel() }
    try await waitFor { connection.notice == .interrupted(automatic:false) }
    #expect(posts == ["Preparing the opening."])
    #expect(bodies.count == 2)
    connection.resume()
    connection.resume()
    let result = try await job.value
    #expect(result.reason == "Ready.")
    #expect(posts.count == 1)
    try #require(bodies.count == 3)
    #expect(bodies[1] == bodies[2])
    #expect(String(decoding:bodies[2],as:UTF8.self).contains("Posted in chat"))
    #expect(connection.notice == nil)
  }

  @Test func offlineRetryIsBoundedAndIgnoresLateNetworkCallbacks() async throws {
    var restored: (@MainActor @Sendable () -> Void)?
    var stopped = false
    let connection = DJConnection { ready in restored = ready; return { stopped = true } }
    var director = Director(provider:.openAI, model:"fixture", key:"fixture", web:false)
    var attempts = 0
    director.transport = { request in
      attempts += 1
      if attempts <= 2 { throw URLError(.notConnectedToInternet) }
      return try Self.response(request,Self.answer)
    }
    let turn = DJTurn(messages:[], playing:true, connection:connection)
    let job = Task { try await run(director,turn) }
    defer { job.cancel() }
    try await waitFor { connection.notice == .interrupted(automatic:true) }
    let online = try #require(restored)
    online()
    try await waitFor { connection.notice == .interrupted(automatic:false) }
    online()
    #expect(stopped && attempts == 2)
    #expect(connection.notice == .interrupted(automatic:false))
    connection.resume()
    let result = try await job.value
    #expect(result.reason == "Ready.")
    #expect(attempts == 3)
  }

  @Test func cancelWhileWaitingDoesNotRetry() async throws {
    let connection = DJConnection()
    let job = Task { try await connection.wait(offline:false) }
    defer { job.cancel() }
    try await waitFor { connection.notice != nil }
    job.cancel()
    do { try await job.value; Issue.record("Expected cancellation") }
    catch is CancellationError {}
    connection.resume()
    #expect(connection.notice == nil)
  }

  @Test func failedAudioIsNotReattachedOrReportedAsHeard() async throws {
    let connection = DJConnection()
    var director = Director(provider:.openAI, model:"gpt-6.3-astra", key:"fixture", web:false)
    var attempts = 0
    director.transport = { request in
      attempts += 1
      let obj = try #require(JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let input = try Director.json(obj["input"]!)
      if attempts == 1 {
        #expect(input.contains("data:audio/pcm;base64,"))
        return try Self.response(request, [:], status:503)
      }
      #expect(!input.contains("data:audio/pcm;base64,"))
      #expect(input.contains("Audio delivery was interrupted"))
      #expect(input.contains("Check deck_status"))
      return try Self.response(request,Self.answer)
    }
    let session = SelectionSession(director:director, catalog:Catalog([]), history:[], current:nil, excluded:[],
      recent:[], playback:Playhead(), queued:[], listenerTurn:true, clipSeconds:10, mixPoints:false,
      placement:.idle, dj:DJTurn(messages:[],playing:true,connection:connection))
    let part: Object = ["type":"input_audio","format":["type":"audio/pcm","sample_rate":24000] as Object,
                        "audio_url":"data:audio/pcm;base64," + Data(count:48000).base64EncodedString()]
    session.pendingClips = [.init(label:"test",display:"test",seconds:1,part:part)]
    let job = Task { try await session.exchange(session.policy(for:1),fixedTools:nil,audioEnabled:true) }
    defer { job.cancel() }
    try await waitFor { connection.notice != nil }
    connection.resume()
    _ = try await job.value
    #expect(attempts == 2)
    #expect(!session.turns.contains { ($0["content"] as? String)?.contains("Audio history") == true })
  }

  @Test(arguments:[401,403,429,503])
  func accountErrorsOnlyOfferReconnectForAnOutage(_ status: Int) async throws {
    let connection = DJConnection()
    var director = Director(provider:.openAI, model:"fixture", key:"", web:false, access:.account)
    director.accountToken = { "fixture" }
    var attempts = 0
    director.streamTransport = { request in
      attempts += 1
      return try Self.response(request,["error":["code":"test","message":"Unavailable"]],status:status)
    }
    let job = Task { try await run(director,DJTurn(messages:[],playing:false,connection:connection)) }
    defer { job.cancel() }
    if status == 503 {
      try await waitFor { connection.notice != nil }
      connection.cancel()
    }
    do { _ = try await job.value; Issue.record("Unexpected completion") }
    catch is CancellationError { #expect(status == 503) }
    catch is PlanFailure { #expect(status != 503) }
    #expect(attempts == 1)
    #expect(connection.notice == nil)
  }

  @Test func reconnectRespectsTheResearchAllowance() async throws {
    let connection = DJConnection(), budget = DJResearchBudget()
    budget.propose(.ongoing)
    let id = try #require(budget.question?.id)
    #expect(budget.approve(1,for:id))
    var director = Director(provider:.openAI, model:"fixture", key:"fixture", web:false)
    var attempts = 0
    director.transport = { request in
      attempts += 1
      if attempts == 1 { throw URLError(.timedOut) }
      return try Self.response(request,Self.answer)
    }
    let turn = DJTurn(messages:[], playing:true, followUp:.ongoing, research:budget, connection:connection)
    let job = Task { try await run(director,turn) }
    defer { job.cancel() }
    try await waitFor { connection.notice != nil }
    connection.resume()
    try await waitFor { budget.question != nil }
    #expect(attempts == 1 && budget.used == 1)
    let next = try #require(budget.question?.id)
    #expect(budget.approve(1,for:next))
    _ = try await job.value
    #expect(attempts == 2 && budget.used == 2)
  }

  @Test func retrySavedRequestAfterProgressPostsRequiresExplicitAction() async throws {
    let domain = "retry-" + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName:domain))
    defer { prefs.removePersistentDomain(forName:domain) }
    prefs.set(true, forKey:"folderMode")
    let line = ChatLine(listener:true,text:"Plan a house set")
    let lines = [line,ChatLine(listener:false,text:"Working on the first mix.")]
    let encoded = try JSONSerialization.jsonObject(with:JSONEncoder().encode(lines))
    prefs.set(try JSONSerialization.data(withJSONObject:["lines":encoded,"notes":"","history":[]] as Object),forKey:"station")
    let failed = DJWork(id:UUID(),started:Date(),kind:.listener,purpose:line.text,outcome:"Request failed")
    prefs.set(try JSONEncoder().encode([failed]),forKey:"recentDJWork.v1")
    var director = Director(provider:.openAI, model:"fixture", key:"fixture", web:false)
    var attempts = 0
    director.transport = { request in
      attempts += 1
      let text = String(decoding:request.httpBody!,as:UTF8.self)
      #expect(text.contains("The listener asked to retry"))
      #expect(text.contains(line.text))
      return try Self.response(request,Self.answer)
    }
    let station = Station(defaults:prefs,output:RouteFixture([RouteFixture.local]).output(),directorFactory:{director})
    #expect(station.connection.notice == .saved(line.id))
    #expect(!station.working && attempts == 0)
    station.catalog = Catalog([Song(id:"test",title:"Fixture",url:URL(fileURLWithPath:#filePath))])
    station.reconnectDJ()
    station.reconnectDJ()
    try await waitFor { !station.working }
    #expect(attempts == 1)
    #expect(station.lines.filter(\.listener) == [line])
    #expect(station.lines.last?.text == "Ready.")
    #expect(station.connection.notice == nil)
  }

  @Test func neverOffersToRestartASetThatAlreadyStarted() {
    let connection = DJConnection()
    let line = ChatLine(listener:true,text:"Start a set")
    var item = DJWork(id:UUID(),started:Date(),kind:.listener,purpose:line.text,outcome:"Request failed")
    item.firstOutputSeconds = 0.5
    connection.restore(line,work:item)
    #expect(connection.notice == nil)
    item.firstOutputSeconds = nil
    item.tracks = ["Already queued"]
    connection.restore(line,work:item)
    #expect(connection.notice == nil)
    item.tracks = []
    connection.restore(ChatLine(listener:true,text:"Different request"),work:item)
    #expect(connection.notice == nil)
    item.outcome = "Stopped"
    connection.restore(line,work:item)
    #expect(connection.notice == nil)
  }

  @Test func outageKeepsTheSameDeckAndHonoursPause() async throws {
    let domain = "live-retry-" + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName:domain))
    let fixture = PassageTests()
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer {
      output.setPlaying(false)
      prefs.removePersistentDomain(forName:domain)
      try? FileManager.default.removeItem(at:fixture.root)
    }
    prefs.set(true,forKey:"folderMode")
    var director = Director(provider:.openAI,model:"fixture",key:"fixture",web:false)
    var attempts = 0
    director.transport = { request in
      attempts += 1
      if attempts == 1 { throw URLError(.networkConnectionLost) }
      return try Self.response(request,Self.answer)
    }
    let a = try fixture.tone("a",120), b = try fixture.tone("b",240)
    let station = Station(defaults:prefs,output:output,directorFactory:{ director })
    station.catalog = Catalog([a,b])
    output.enqueue([a,b],replace:true,start:true)
    try await waitFor { station.audio.playing && station.audio.upcoming.first?.id == "b" && !hardware.blocks.isEmpty }
    let playID = try #require(station.audio.head.playID)
    station.send("What is playing?")
    try await waitFor { station.connection.notice != nil }
    let blocks = hardware.blocks.count
    try await waitFor { hardware.blocks.count > blocks }
    #expect(station.audio.head.playID == playID)
    station.toggle()
    try await waitFor { !station.audio.playing }
    station.reconnectDJ()
    try await waitFor { !station.working }
    #expect(!station.audio.playing)
    #expect(station.audio.head.playID == playID)
    #expect(station.audio.upcoming.map(\.id) == ["b"])
    #expect(attempts == 2)
  }

  @Test(arguments:[false,true])
  func stopOrNewDirectionInvalidatesPendingReconnect(_ redirect: Bool) async throws {
    let domain = "cancel-retry-" + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName:domain))
    defer { prefs.removePersistentDomain(forName:domain) }
    prefs.set(true,forKey:"folderMode")
    var director = Director(provider:.openAI,model:"fixture",key:"fixture",web:false)
    var attempts = 0
    director.transport = { request in
      attempts += 1
      if attempts == 1 { throw URLError(.timedOut) }
      #expect(String(decoding:request.httpBody!,as:UTF8.self).contains("Change direction"))
      return try Self.response(request,Self.answer)
    }
    let station = Station(defaults:prefs,output:RouteFixture([RouteFixture.local]).output(),directorFactory:{director})
    station.send("Start a set")
    try await waitFor { station.connection.notice != nil }
    if redirect { station.send("Change direction") } else { station.stopDJ() }
    station.reconnectDJ()
    try await waitFor { !station.working }
    #expect(attempts == (redirect ? 2 : 1))
    #expect(station.connection.notice == nil)
  }
}
