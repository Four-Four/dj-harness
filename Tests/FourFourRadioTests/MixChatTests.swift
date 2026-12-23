import AVFoundation
import Testing
@testable import FourFourRadio

extension PassageTests {
  @Test func mixChatRejectsBadCuesWithoutRejectingMusic() {
    let chat = MixChat()
    let rows: [Object] = [
      ["beat":7,"text":"  The horn is back.  "],
      ["beat":-1,"text":"Early"],["beat":10,"text":"Too late"],
      ["beat":1.5,"text":"Between"],["beat":true,"text":"Boolean"],
      ["beat":5,"text":String(repeating:"a",count:321)],["beat":3,"text":"  "],
      ["beat":0,"text":"Here comes the piano."]
    ]
    let cues = chat.cues(rows,beats:10)
    #expect(cues.map(\.beat) == [0,7])
    #expect(cues.last?.text == "The horn is back.")
    #expect(cues.allSatisfy { $0.direction == chat.direction })
    #expect(chat.cues([["beat":2,"text":"First"],["beat":2,"text":"Second"],
                      ["beat":4,"text":"First"]] as [Object],beats:10).count == 1)
  }

  @Test @MainActor func mixChatFollowsMusicThroughTheStationWithoutAnotherModelRequest() async throws {
    let key = "mix-chat-" + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName:key))
    prefs.set(true,forKey:"folderMode")
    defer {
      prefs.removePersistentDomain(forName:key)
      try? FileManager.default.removeItem(at:root)
    }
    var songs = try library()
    // Two queued successors keep ordinary refill requests out of the test.
    songs["e"] = try tone("e",900)
    let rows = try #require(JSONSerialization.jsonObject(with:JSONEncoder().encode(parts)) as? [Object])
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    let note = "Hear that little drum figure under the piano?"
    let stale = "The old plan should never appear."
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var requests = 0
    director.transport = { request in
      requests += 1
      let body = try #require(try JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let input = try #require(body["input"] as? [Object])
      let context = try AstraPayload.station(input)
      let name: String, args: Object
      switch requests {
      case 1:
        let brief = try AstraPayload.developer(body)
        #expect(brief.contains("chat_cues") && brief.contains("reply.message"))
        #expect(context["records_since_chat"] as? Int == 0)
        name = "list_tracks"; args = [:]
      case 2:
        name = "compose_passage"
        args = ["parts":rows,"chat_cues":[["beat":2,"text":note],["beat":8,"text":stale]] as [Object]]
      case 3:
        let result = try #require(input.compactMap { $0["output"] as? String }.last)
        let prepared = try #require(JSONSerialization.jsonObject(with:Data(result.utf8)) as? Object)
        #expect(prepared["chat_beats"] as? [Int] == [2,8])
        let id = try #require(prepared["passage"] as? String)
        name = "choose_tracks"
        args = ["ids":["a","b","c","d","e"],"use_passages":[id],"activity":"Private work summary"]
      case 4:
        #expect((context["conversation"] as? [[String:String]])?.contains { $0["text"] == note } == true)
        name = "reply"
        args = ["message":"Okay."]
      default: throw PlayerIssue("Unexpected request for commentary.")
      }
      let block: Object = ["type":"function_call","name":name,"call_id":UUID().uuidString,
                           "arguments":try Director.json(args)]
      return (try JSONSerialization.data(withJSONObject:["output":[block]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let station = Station(defaults:prefs,output:output,directorFactory:{ director })
    station.catalog = Catalog(Array(songs.values))
    station.mixPoints = true
    station.researchBudget.stop()
    station.send("Play a layered house set.")
    try await waitFor { !station.working }
    try #require(station.issue == nil)
    #expect(station.lines.count == 1)
    try await waitFor { station.lines.last?.text == note }
    #expect(requests == 3 && station.lines.count == 2)
    #expect(station.audio.head.passage && station.audio.head.position >= 1.9)
    let journal = try #require(prefs.data(forKey:"station"))
    #expect(String(decoding:journal,as:UTF8.self).contains(note))
    station.send("Less chat please.")
    try await waitFor { !station.working }
    try await waitFor { station.work.receipts.contains { $0.contains("Completed ") } }
    #expect(station.lines.map(\.text) == ["Play a layered house set.",note,"Less chat please.","Okay."])
    #expect(requests == 4)
    #expect(station.issue == nil)
    let played = try #require(station.setArchive.sets.first)
    #expect(played.cues.filter { !$0.layer }.map(\.title).prefix(3) == ["a","b","c"])
    #expect(played.cues.contains { $0.layer && $0.deck == 4 && $0.title == "d" && $0.loop == 2 })
    #expect(played.cues.map(\.frame) == played.cues.map(\.frame).sorted())
  }
}
