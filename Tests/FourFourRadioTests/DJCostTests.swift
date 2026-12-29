import AVFoundation
import Testing
@testable import FourFourRadio

struct DJCostTests {
  func object(_ value: String) throws -> Object {
    try #require(JSONSerialization.jsonObject(with:Data(value.utf8)) as? Object)
  }

  @Test func oneMoveAndCueMatchAFullRewriteAndPreserveEarlierDraft() async throws {
    let fixture = PassageTests()
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try fixture.library()
    let catalog = Catalog(Array(songs.values))
    let studio = PassageStudio()
    let dj = DJTurn(messages:[],playing:true,deckControl:{ _ in "Rejected · timing fixture" })
    func rows(_ parts: [PassageDraft.Part]) throws -> [Object] {
      try #require(JSONSerialization.jsonObject(with:JSONEncoder().encode(parts)) as? [Object])
    }
    func call(_ args: Object) async throws -> String {
      try await studio.perform("compose_passage",args:args,dj:dj,library:catalog,active:songs,allowance:0) { _ in true }.0
    }
    let first = try object(await call(["parts":try rows(fixture.parts),"chat_cues":[["beat":1,"text":"Original"] as Object]]))
    let key = try #require(first["passage"] as? String)
    let edits: [Object] = [["part":4,"cue_seconds":1.49,"move":["beat":5,"low":0.3] as Object]]
    let patch: Object = ["based_on":key,"edits":edits]
    let delta = try await call(patch)
    let change = try object(delta)
    let second = try #require(change["passage"] as? String)
    let revised = try #require(studio.drafts[second])
    let changed = try #require(change["changed_parts"] as? [Object])
    #expect(changed.count == 1 && changed.first?["part"] as? Int == 4)
    #expect(changed.first?["cue_seconds"] as? Double == 1.5)
    #expect(change["next_start"] != nil && change["timing_warning"] != nil && change["parts"] == nil)
    #expect(revised.chatCues.isEmpty && studio.drafts[key]?.chatCues.count == 1)
    #expect(studio.drafts[key]?.draft.parts == fixture.parts)

    var expected = fixture.parts
    expected[3].cue_seconds = 1.49
    expected[3].moves?[1].low = 0.3
    let rewrite: Object = ["based_on":key,"parts":try rows([expected[3]])]
    let reference = try object(await call(rewrite))
    let alternative = try #require(studio.drafts[reference["passage"] as? String ?? ""])
    #expect(revised.draft.parts == expected && alternative.draft.parts == expected)
    let a = try PassagePlayer.excerpt(revised,beat:0,seconds:5)
    let b = try PassagePlayer.excerpt(alternative,beat:0,seconds:5)
    try #require(a.frameLength == 240000 && a.frameLength == b.frameLength)
    try #require(a.format.channelCount == 2 && b.format.channelCount == 2)
    for channel in 0..<2 {
      let left = UnsafeBufferPointer(start:a.floatChannelData![channel],count:Int(a.frameLength))
      let right = UnsafeBufferPointer(start:b.floatChannelData![channel],count:Int(b.frameLength))
      #expect(left.elementsEqual(right))
      #expect(left.contains { abs($0) > 0.01 })
    }
    let full = try object(await call(["based_on":second,"full":true]))
    let raw = try #require(full["draft"] as? Object)
    let parts = try #require(raw["parts"] as? [Object])
    #expect(try PassageDraft.decode(parts).parts == expected)
    #expect(full["passage"] as? String == second && studio.drafts.count == 3)
    var originalReport = alternative.metadata
    originalReport["timing_warning"] = change["timing_warning"]
    let before = try Director.json(rewrite).utf8.count + Director.json(originalReport).utf8.count
    let after = try Director.json(patch).utf8.count + delta.utf8.count
    print("DJ93 revision bytes \(before) -> \(after), stereo frames \(a.frameLength)")
    #expect(after < before)
  }

  @Test func editsUsePartIdentityAndRejectInvalidChanges() throws {
    var parts = PassageTests().parts
    parts.append(.init(deck:1,id:"a",start:7,end:9,cue_seconds:10))
    let base = PassageDraft(parts:parts)
    let draft = try base.edited([["part":5,"cue_seconds":4],["part":2,"move":["beat":2.5,"high":0.5]],
                                 ["part":4,"remove_move":7]])
    #expect(draft.parts[0] == parts[0] && draft.parts[4].cue_seconds == 4)
    #expect(draft.parts[1].moves?.map(\.beat) == [1,2.5,4])
    #expect(draft.parts[3].moves?.map(\.beat) == [0,5,6,8])
    let invalid: [Object] = [
      ["part":0,"start":1],["part":6,"start":0],["part":1,"end":9],["part":1,"remove_move":7],
      ["part":1,"move":["beat":1,"gain":1.1]],["part":1,"move":["beat":2,"bass":0.2]],
      ["part":2,"cue_seconds":true],["part":2,"wrong":true],["part":2,"move":["gain":0.5]]
    ]
    for row in invalid {
      #expect(throws:PlayerIssue.self) { try base.edited([["part":5,"cue_seconds":2],row]) }
    }
    #expect(base.parts == parts)
  }

  func library(_ count: Int, memory: URL? = nil) -> Catalog {
    var songs = [Song]()
    for i in 0..<count {
      let genre = i.isMultiple(of:2) ? "House" : "Techno"
      let bpm: Double = i.isMultiple(of:3) ? 132 : 123
      songs.append(Song(id:"t\(i)",title:"Record \(i)",artist:"Artist \(i)",genre:genre,bpm:bpm,
                        duration:300,url:URL(fileURLWithPath:"/private/fixture/\(i)")))
    }
    return Catalog(songs,memoryURL:memory)
  }

  @Test func snapshotsPreserveFiltersPagesEligibilityAndAccessToTheWholeLibrary() throws {
    let catalog = library(1000)
    let searches = DJSearchSets()
    let director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var offered = Set<String>()
    func list(_ args: Object, excluding: Set<String> = []) throws -> Object {
      let request = try searches.query(args)
      var result = try LibraryExploration.Session.catalogue(args,in:catalog,director:director,
        excluding:excluding,offered:&offered,scope:request)
      searches.save(request,into:&result)
      return result
    }
    let count = try list(["genre":"House","count_only":true,"save_as":"house"])
    #expect(count["total_matches"] as? Int == 500 && count["rows"] == nil && offered.isEmpty)
    let query: Object = ["bpm_min":130,"save_as":"fast","limit":2]
    let scope = try searches.query(query)
    let page = catalog.rankedPage(query,excluding:[],scope:scope)
    var response = page.response(catalog:catalog)
    searches.save(scope,into:&response)
    #expect(page.total == 334 && page.rows.count == 2 && searches.counts["fast"] == 334)
    let narrowed = try list(["within":["house","fast"],"limit":3,"offset":1,"columns":["bpm"]],excluding:["t6"])
    #expect(narrowed["total_matches"] as? Int == 166 && narrowed["next_offset"] as? Int == 4)
    #expect((narrowed["rows"] as? [[String]])?.compactMap(\.first) == ["t12","t18","t24"])
    #expect(offered == ["t12","t18","t24"])
    let brief = try list(["within":["house","fast"],"only_ids":["t0","t6","t7","t12","t14"],"columns":["artist","title"]])
    let full = try list(["genre":"House","bpm_min":130])
    let selected = try #require(brief["rows"] as? [[String]])
    let all = try #require(full["rows"] as? [[String]])
    #expect(selected == Array(all.prefix(3)))
    let large = try Director.json(full).utf8.count
    let small = try Director.json(brief).utf8.count
    print("DJ93 catalogue result bytes \(large) (\(all.count) matches) -> \(small) (3 requested rows)")
    #expect(small < large / 10)
    let difference = try list(["within":["house"],"without":["fast"],"save_as":"house","count_only":true])
    #expect(difference["total_matches"] as? Int == 333 && searches.counts["house"] == 333)
    let scoped = try searches.query(["within":["house"]])
    let sorted = catalog.rankedPage([:],excluding:["t2"],scope:scoped)
    #expect(sorted.total == 332 && !sorted.rows.contains { $0.id == "t2" })
    let entire = try list(["limit":1000])
    #expect((entire["rows"] as? [[String]])?.count == 1000)
    #expect(throws:PlayerIssue.self) { try list(["within":["missing"]]) }
    #expect(throws:PlayerIssue.self) { try list(["without":"fast"]) }
    #expect(throws:PlayerIssue.self) { try list(["save_as":" "]) }
    #expect(throws:PlayerIssue.self) { try DJSearchSets().query(["within":["house"]]) }
  }

  @Test @MainActor func firstStudioClipIsDebitedOnceWhenOpeningMemory() async throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    let songs = try f.library(), lead = try #require(songs["a"])
    let catalog = Catalog(Array(songs.values),memoryURL:f.root.appendingPathComponent("music.sqlite"))
    let engine = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    let dj = DJTurn(messages:[],playing:true)
    let head = Playhead(song:lead,bpm:120)
    let pcm = try RecentMixTests().tone(0.1)
    for _ in 0..<4 { dj.sampleBank.recent.append(pcm,head:head) }
    let session = SelectionSession(director:engine,catalog:catalog,history:[],current:lead,excluded:[],
      recent:[],playback:head,queued:[],listenerTurn:true,clipSeconds:8,mixPoints:true,placement:.idle,dj:dj)
    let reply = SelectionSession.ToolReply()
    let result = try await session.studioTool("review_performance",["seconds":2,"listen":true],reply:reply)
    #expect(result != nil)
    let research = try #require(session.research)
    #expect(session.clipBudget == 6)
    #expect(research.options.audioSeconds - research.activity.seconds == session.clipBudget)
    #expect(research.takeClips().count == 1)
  }

  @Test @MainActor func combinedChecksAndSearchesWorkAcrossRepliesAndTurns() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:root) }
    let catalog = library(20,memory:root.appendingPathComponent("memory.sqlite"))
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var requests = 0
    let jobs = RadioStems(lookup:{ url in url.lastPathComponent == "1" ? ["vocals":url] : [:] },
      render:{ _ in Issue.record("A status check started separation"); return [:] },report:{ _ in })
    let deck: Object = ["rendering":["passage":"live","parts":[["deck":1]] ] as Object,
      "scheduled":[["passage":"future","parts":[["deck":2]]] as Object],
      "recent":["Receipt"],"presented_seconds":15,"next_start":["earliest_cue_seconds":60]]
    let status = try Director.json(deck)
    let dj = DJTurn(messages:[],playing:true,deckControl:{ _ in status },stems:jobs)
    director.transport = { request in
      requests += 1
      let data = try #require(request.httpBody)
      let body = try #require(try JSONSerialization.jsonObject(with:data) as? Object)
      let input = try #require(body["input"] as? [Object])
      #expect(body["parallel_tool_calls"] as? Bool == true)
      let tools = try #require(body["tools"] as? [Object])
      for tool in ["list_tracks","search_library"] {
        let schema = try #require(tools.first { $0["name"] as? String == tool }?["parameters"] as? Object)
        #expect((schema["properties"] as? Object)?["within"] != nil)
      }
      func response(_ id: String) throws -> String {
        try #require(input.first { $0["call_id"] as? String == id && $0["type"] as? String == "function_call_output" }?["output"] as? String)
      }
      func call(_ id: String, _ name: String, _ args: Object) throws -> Object {
        ["type":"function_call","name":name,"call_id":id,"arguments":try Director.json(args)]
      }
      let calls: [Object]
      switch requests {
      case 1:
        calls = try [
          call("decks","deck_status",["stem_ids":["t1","t2","t6"],"compact":true]),
          call("house","list_tracks",["genre":"House","save_as":"house","count_only":true]),
          call("fast","search_library",["bpm_min":130,"save_as":"fast","count_only":true])]
      case 2:
        let checks = try object(response("decks"))
        #expect(checks["rendering"] as? String == "live" && checks["scheduled"] as? [String] == ["future"])
        #expect(checks["next_start"] != nil && checks["recent"] == nil)
        #expect(checks["stems"] as? [String:String] == ["t1":"Ready · vocals","t2":"No stems prepared","t6":"Supply a known recording ID."])
        #expect(try object(response("house"))["total_matches"] as? Int == 10)
        #expect(try object(response("fast"))["total_matches"] as? Int == 7)
        calls = try [call("unknown","request_stems",["ids":["t2","t6"]]),
                     call("original","deck_status",[:]),
                     call("known","request_stems",["ids":["t1","t2"],"check_only":true])]
      case 3:
        #expect(try response("unknown").contains("known recording ID"))
        #expect(try response("original") == status)
        #expect(try object(response("known"))["t2"] as? String == "No stems prepared")
        calls = try [call("done","reply",["message":"Ready"])]
      case 4:
        let context = try AstraPayload.station(input)
        #expect(context["saved_searches"] as? [String:Int] == ["house":10,"fast":7])
        calls = try [call("lookup","list_tracks",["within":["house","fast"],"only_ids":["t6","t7","t12"]])]
      case 5:
        let matches = try object(response("lookup"))
        #expect((matches["rows"] as? [[String]])?.compactMap(\.first) == ["t12","t6"])
        calls = try [call("choose","choose_tracks",["ids":["t6"],"reason":"Next up"])]
      default: throw PlayerIssue("Unexpected request")
      }
      return (try JSONSerialization.data(withJSONObject:["output":calls]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    for n in 0..<2 {
      let choice = try await director.select(catalog:catalog,instructions:[],notes:"",history:[],
        current:catalog.songs[1],excluded:["t1"],queued:[catalog.songs[2]],mixPoints:true,dj:dj)
      if n == 0 { #expect(choice.replyOnly && requests == 3) }
      else { #expect(choice.ids == ["t6"] && requests == 5) }
    }
  }
}

extension DJCostTests {
  // Count all provider-bound bytes, including tool definitions on every call.
  // The model replies are scripted. Provider tokens, billing and cache hits
  // cannot be inferred from this size comparison.
  @Test @MainActor func compareCompleteRequestsForTheSameSelection() async throws {
    enum Mode: CaseIterable { case separate, grouped, reused }
    let catalog = library(1000)
    let jobs = RadioStems(lookup:{ _ in [:] },render:{ _ in
      Issue.record("The DJ requested a check only"); return [:]
    },report:{ _ in })
    let initial: Object = ["bpm_min":130,"genre":"House","columns":["artist","title"]]
    let columns = ["bpm","genre","duration_seconds","rating"]
    let shortlist = ["t6","t330","t876"]
    var totals = [Int]()
    var details = [[String]]()
    for mode in Mode.allCases {
      let domain = "dj-cost-fixture-" + UUID().uuidString
      let defaults = try #require(UserDefaults(suiteName:domain))
      defer { defaults.removePersistentDomain(forName:domain) }
      let ledger = DJSpending(defaults)
      var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
      director.descriptionEffort = .high
      ledger.configure(.openAI,director.model,.apiKey)
      let dj = DJTurn(messages:[],playing:true,spending:ledger,deckControl:{ _ in
        #"{"next_start":{"id":"t2","earliest_cue_seconds":64},"presented_seconds":12,"order":["t1","t2"]}"#
      },stems:jobs)
      func call(_ id: String, _ name: String, _ args: Object) throws -> Object {
        ["type":"function_call","call_id":id,"name":name,"arguments":try Director.json(args)]
      }
      var first = initial
      if mode == .reused { first["save_as"] = "fast" }
      let search = try call("list","list_tracks",first)
      let checks = try [call("state","deck_status",[:]),
                        call("one","request_stems",["id":"t1","check_only":true]),
                        call("two","request_stems",["id":"t2","check_only":true])]
      let combined = try call("together","deck_status",["stem_ids":["t1","t2"]])
      var rounds: [[Object]]
      switch mode {
      case .separate: rounds = ([search] + checks).map { [$0] }
      case .grouped: rounds = [[search] + checks]
      case .reused: rounds = [[search,combined]]
      }
      var next = mode == .reused ? ["within":["fast"],"only_ids":shortlist] as Object : initial
      next["columns"] = columns
      rounds.append([try call("shortlist","list_tracks",next)])
      rounds.append([try call("choose","choose_tracks",["ids":["t330"],"reason":"Next recording"])])
      var sizes = [Int]()
      director.transport = { request in
        let data = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with:data) as? Object)
        #expect((body["reasoning"] as? Object)?["effort"] as? String == "high")
        let input = try #require(body["input"] as? [Object])
        let current = try #require(rounds.first)
        rounds.removeFirst()
        if rounds.isEmpty {
          func output(_ call: String) throws -> String {
            guard let raw = input.first(where: { $0["call_id"] as? String == call && $0["output"] != nil })?["output"] as? String else {
              throw PlayerIssue("Missing result for \(call)")
            }
            return raw
          }
          #expect(try object(output("list"))["total_matches"] as? Int == 167)
          let rows = try #require(try object(output("shortlist"))["rows"] as? [[String]])
          let selected = rows.filter { shortlist.contains($0[0]) }
          #expect(selected.count == 3)
          if mode == .separate { details = selected } else { #expect(details == selected) }
          if mode == .reused {
            let state = try object(output("together"))
            #expect(state["next_start"] != nil)
            #expect(state["stems"] as? [String:String] == ["t1":"No stems prepared","t2":"No stems prepared"])
          } else {
            #expect(try object(output("state"))["next_start"] != nil)
            for id in ["one","two"] { #expect(try output(id) == "No stems prepared") }
          }
        }
        sizes.append(data.count)
        let response: Object = ["output":current,"usage":["input_tokens":1000,"output_tokens":100]]
        return (try JSONSerialization.data(withJSONObject:response),
                HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
      }
      let selection = try await director.select(catalog:catalog,instructions:[],notes:"",history:[],
        current:catalog.songs[1],excluded:["t1","t2"],queued:[catalog.songs[2]],clipSeconds:30,mixPoints:true,dj:dj)
      #expect(rounds.isEmpty && selection.ids == ["t330"])
      #expect(sizes.count == (mode == .separate ? 6 : 3))
      totals.append(sizes.reduce(0,+))
      print("DJ93 \(mode) request bytes \(sizes) total \(sizes.reduce(0,+))")
    }
    #expect(totals[0] > totals[1] && totals[1] > totals[2])
  }
}
