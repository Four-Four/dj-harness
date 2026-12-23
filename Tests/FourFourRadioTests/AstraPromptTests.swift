import Foundation
import Testing
@testable import FourFourRadio

// Read the serialized request independently of the app's prompt builder.
enum AstraPayload {
  static func developer(_ body: Object) throws -> String {
    let first = try #require((body["input"] as? [Object])?.first)
    #expect(body["instructions"] == nil)
    #expect(first["role"] as? String == "developer")
    let part = try #require((first["content"] as? [Object])?.first)
    #expect((part["prompt_cache_breakpoint"] as? Object)?["mode"] as? String == "explicit")
    return try #require(part["text"] as? String)
  }

  static func station(_ input: [Object]) throws -> Object {
    try #require(input.count >= 4)
    var context = Object()
    for (i, message) in input[1...3].enumerated() {
      #expect(message["role"] as? String == "user")
      let text: String
      if i < 2 {
        let part = try #require((message["content"] as? [Object])?.first)
        #expect((part["prompt_cache_breakpoint"] as? Object)?["mode"] as? String == "explicit")
        text = try #require(part["text"] as? String)
      } else { text = try #require(message["content"] as? String) }
      let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
      #expect(Set(context.keys).isDisjoint(with:object.keys))
      context.merge(object) { _, new in new }
    }
    return context
  }

  static func allowed(_ body: Object) throws -> Set<String> {
    let choice = try #require(body["tool_choice"] as? Object)
    #expect(choice["type"] as? String == "allowed_tools")
    let tools = try #require(choice["tools"] as? [Object])
    return Set(tools.compactMap { ($0["name"] ?? $0["type"]) as? String })
  }
}

struct AstraPromptTests {
  @Test func sameStationSharesPrefixAcrossPlayheadChangesAndKeepsEveryRequest() async throws {
    let songs = (0..<25).map { i in
      Song(id:"id-\(i)", title:"Track \(i)", artist:"Artist \(i)", genre:"House", bpm:123, duration:310,
           url:URL(fileURLWithPath:"/private/never-send-me"))
    }
    let catalog = Catalog(songs)
    let messages = (0..<26).map { ChatLine(listener:$0.isMultiple(of:2), text:"Question or answer #\($0).") }
    let requests = messages.filter(\.listener).map(\.text)
    let dj = DJTurn(messages:messages, playing:true, canSchedule:true)
    var director = Director(provider:.openAI, model:"gpt-6.3-astra", key:"fixture", web:true)
    var previous: String?
    var position = 0
    director.transport = { request in
      let data = try #require(request.httpBody)
      #expect(!String(decoding:data, as:UTF8.self).contains("never-send-me"))
      let body = try #require(try JSONSerialization.jsonObject(with:data) as? Object)
      #expect((body["prompt_cache_options"] as? Object)?["mode"] as? String == "implicit")
      #expect(try AstraPayload.developer(body).contains("You are the DJ"))
      let input = try #require(body["input"] as? [Object])
      let context = try AstraPayload.station(input)
      let prefix = try Director.json([body["tools"]!, Array(input.prefix(3))])
      if let previous { #expect(prefix == previous) }
      previous = prefix
      #expect(context["position_seconds"] as? Int == position)
      #expect(context["earlier_listener_messages_oldest_first"] as? [String] == [requests[0]])
      #expect(context["listener_messages_oldest_first"] == nil)
      #expect(context["conversation"] as? [[String:String]] == dj.conversation)
      #expect((context["library"] as? Object)?["playable"] as? Int == songs.count)
      #expect(context["notebook"] as? String == "Keep key changes subtle")
      #expect(context["set_plan"] as? String == "Follow the bass")
      #expect(context["requests_available"] as? Int == 12)
      let reply: Object = ["type":"function_call","name":"reply","arguments":"{}","call_id":"answer"]
      return (try JSONSerialization.data(withJSONObject:["output":[reply]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    var playback = Playhead()
    for t in [12, 43] {
      playback.position = Double(t)
      position = t
      _ = try await director.select(catalog:catalog, instructions:requests, notes:"Keep key changes subtle",
        history:songs.prefix(20).map(\.id), current:songs[20], excluded:[], playback:playback, queued:[songs[21]],
        setPlan:"Follow the bass", clipSeconds:30, dj:dj)
    }
    #expect(previous != nil)
  }

  @Test func compactRowsPreserveOrderUnknownsAndFullProfiles() throws {
    let rows: [Object] = (0..<20).map { i in
      var row: Object = ["id":"id-\(i)", "title":"Song \(i)", "artist":"Test", "genre":"Techno",
        "duration_seconds":279, "playlists":["A","B"], "key":"7A", "rekordbox_play_count":i,
        "director_profile":["tags":["vocals","late"],"note":"Bass at :28"] as Object]
      if i.isMultiple(of:2) { row["bpm"] = 131.75 }
      return row
    }
    var page: Object = ["tracks":rows, "next_offset":20]
    let before = try Director.json(page).utf8.count
    AstraPrompt.packTracks(&page, fields:["tracks"])
    let after = try Director.json(page).utf8.count
    print("Astra fixture, 20 results in JSON bytes: \(before) -> \(after)")
    #expect(after < before * 3 / 4)
    #expect(page["next_offset"] as? Int == 20)
    let table = try #require(page["tracks"] as? Object)
    let columns = try #require(table["columns"] as? [String])
    let values = try #require(table["rows"] as? [[Any]])
    #expect(values.count == rows.count)
    for (actual, expected) in zip(values,rows) {
      let decoded = Dictionary(uniqueKeysWithValues:zip(columns,actual)).filter { !($0.value is NSNull) }
      #expect(try Director.json(decoded) == Director.json(expected))
    }
  }
}

extension AstraPromptTests {
  @Test func finalRequestKeepsTheSearchPrefixAndRestrictsActions() async throws {
    let songs = (1...5).map { Song(id:"id\($0)", title:"Song \($0)", artist:"Sax", genre:"Jazz",
                                    url:URL(fileURLWithPath:"/fixture")) }
    var director = Director(provider:.openAI, model:"gpt-6.3-astra-2026-12-01", key:"fixture", web:true)
    var prefix = ""
    var calls = 0
    director.transport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let input = try #require(body["input"] as? [Object])
      let tools = try #require(body["tools"] as? [Object])
      let stable = try Director.json([tools,Array(input.prefix(4))])
      let block: Object
      if calls == 1 {
        #expect(body["tool_choice"] == nil)
        prefix = stable
        block = ["type":"function_call","name":"search_library","call_id":"lookup","arguments":"{}"]
      } else {
        #expect(prefix == stable)
        let callable = try AstraPayload.allowed(body)
        #expect(callable == ["choose_tracks","reply"])
        #expect(!callable.contains("web_search") && !callable.contains("listen"))
        let result = try #require(input.first { $0["type"] as? String == "function_call_output" })
        #expect(result["call_id"] as? String == "lookup")
        let data = try #require(result["output"] as? String)
        let page = try #require(try JSONSerialization.jsonObject(with:Data(data.utf8)) as? Object)
        let table = try #require(page["tracks"] as? Object)
        let values = try #require(table["rows"] as? [[Any]])
        #expect(Set(values.compactMap { $0.first as? String }) == Set(songs.map(\.id)))
        let preview = DirectorMessage.result(1,tool:"search_library",value:data).preview
        #expect(preview.contains("5 results") && preview.contains("Sax"))
        block = ["type":"function_call","name":"choose_tracks","call_id":"pick","arguments":#"{"ids":["id2"]}"#]
      }
      return (try JSONSerialization.data(withJSONObject:["output":[block]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let pick = try await director.select(catalog:Catalog(songs), instructions:["Jazz"],notes:"",history:[],
      current:nil,excluded:[],clipSeconds:30,dj:DJTurn(messages:[],playing:false,requestLimit:2))
    #expect(pick.ids == ["id2"] && calls == 2)
  }

  @Test func activityStoresProviderReadAndWriteCountsAcrossReplies() throws {
    let director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var item = DJWork(id:UUID(), started:Date(), kind:.research, purpose:"Investigate")
    let legacy = try JSONEncoder().encode(item)
    #expect(try JSONDecoder().decode(DJWork.self, from:legacy).inputTokens == nil)
    for cached in [0, 900] {
      let details: Object = ["cached_tokens":cached,"cache_write_tokens":1000-cached]
      let usage: Object = ["input_tokens":1100,"input_tokens_details":details,"output_tokens":50]
      let entry = DescriptionUsage(director:director,response:["usage":usage],tracks:0)
      item.record(.init(1,RadioIdentity.title,"Usage","",usage:entry))
    }
    let saved = try JSONDecoder().decode(DJWork.self, from:JSONEncoder().encode(item))
    #expect(saved.reusedTokens == 900 && saved.inputTokens == 2200 && saved.writtenTokens == 1100)
    #expect(saved.usageHelp.contains("900"))
  }
}
