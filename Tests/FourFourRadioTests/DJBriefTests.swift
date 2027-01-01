// SPDX-License-Identifier: MIT
import Foundation
import Testing
@testable import FourFourRadio

struct DJBriefTests {
  // Exercise both wire formats. Lookup must not silently become a prerequisite
  // for discovery, fetch audio, or change the next request's signed prefix.
  @MainActor @Test(arguments: Provider.allCases, [false,true])
  func helpRoundTrip(_ provider: Provider, _ withStems: Bool) async throws {
    let openAI = provider == .openAI
    var engine = Director(provider:provider, model:openAI ? "gpt-6.3-astra" : "fixture", key:"fixture", web:false)
    let track = Song(id:"a",title:"Example",url:URL(fileURLWithPath:"/fixture/test.wav"))
    var firstBrief = "", firstTools = "", count = 0
    let turn = DJTurn(messages:[],playing:true,deckControl:{ _ in "{}" },
      stems:withStems ? RadioStems(render:{ _ in [:] },report:{ _ in }) : nil,
      stemUpdates:{ fresh in
        guard withStems, fresh, count == 1 else { return [] }
        return [["passage":"pending-42","seconds_to_render":32,"ready":[["id":"a","stem_set":"original"]]]]
      })
    engine.transport = { request in
      count += 1
      let data = try #require(request.httpBody)
      let body = try #require(try JSONSerialization.jsonObject(with:data) as? Object)
      let tools = try #require(body["tools"] as? [Object])
      let names = Set(tools.compactMap { $0["name"] as? String })
      let brief: String
      if openAI { brief = try AstraPayload.developer(body) }
      else { brief = try #require(body["system"] as? String) }
      let encoded = try Director.json(tools)
      let call: String
      let args: Object
      if count == 1 {
        firstBrief = brief
        firstTools = encoded
        for name in ["tool_help","sample_bank","compose_passage","groovebox","choose_tracks","compare_stems","review_performance"] {
          #expect(names.contains(name))
        }
        #expect(brief.contains("almost never simply") && brief.contains("No quotas"))
        #expect(brief.contains("tool_help") && !brief.contains("morph_to"))
        #expect(!brief.contains("set_studio") && brief.contains("request_stems") == withStems)
        #expect(brief.contains("stem_updates") == withStems)
        #expect(brief.contains("Both main decks") && brief.contains("drums, bass, vocals and instruments"))
        #expect(!brief.contains("[] to finalize") && !encoded.contains("[] means final"))
        #expect(encoded.contains("lead_stems"))
        #expect(!String(decoding:data,as:UTF8.self).contains("pending-42"))
        #expect(names.contains("listen") == openAI)
        #expect(brief.contains("rehearse_passage") == openAI)
        call = "tool_help"
        args = ["tools":["groovebox","sample_bank","compose_passage","set_studio"]]
      } else {
        #expect(count == 2 && brief == firstBrief && encoded == firstTools)
        var messages = try #require(body[openAI ? "input" : "messages"] as? [Object])
        if withStems {
          let last = messages.popLast()
          let notice = try Director.json(try #require(last))
          #expect(notice.contains("stem_updates") && notice.contains("pending-42"))
          #expect(notice.contains("seconds_to_render"))
        }
        let output: String
        if openAI {
          output = try #require(messages.last?["output"] as? String)
        } else {
          let results = try #require(messages.last?["content"] as? [Object])
          output = try #require(results.first?["content"] as? String)
        }
        let help = try #require(try JSONSerialization.jsonObject(with:Data(output.utf8)) as? [String:String])
        #expect(help.count == 4)
        #expect(help["groovebox"]?.contains("morph_to") == true)
        #expect(help["compose_passage"]?.contains("answer:") == true)
        #expect(help["compose_passage"]?.contains("eta_s") == true)
        #expect(help["compose_passage"]?.contains("stem_moves") == true)
        #expect(help["sample_bank"]?.contains("channel_ranges") == true)
        #expect(help["sample_bank"]?.contains("hear_key") == openAI)
        #expect(help["set_studio"] == "Unavailable on this turn.")
        #expect(!String(decoding:data,as:UTF8.self).contains("audio_url"))
        call = "reply"
        args = ["message":"Ready"]
      }
      let result: Object
      if openAI {
        let block: Object = ["type":"function_call","call_id":"test","name":call,"arguments":try Director.json(args)]
        result = ["output":[block]]
      } else {
        let block: Object = ["type":"tool_use","id":"test","name":call,"input":args]
        result = ["content":[block],"stop_reason":"tool_use"]
      }
      return (try JSONSerialization.data(withJSONObject:result),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let selection = try await engine.select(catalog:Catalog([track]),instructions:[],notes:"",history:[],
      current:track,excluded:["a"],clipSeconds:12,mixPoints:true,dj:turn)
    #expect(count == 2 && selection.replyOnly && selection.ids.isEmpty)
  }

  @MainActor @Test func openingAndRefillUseOnlyRelevantInstructions() throws {
    let dj = DJTurn(messages:[],playing:false,canSchedule:true,deckControl:{ _ in "" },
      startOpening:{ _,_ in Playhead() },openingClock:OpeningClock(),playedSet:PlayedSet())
    let engine = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:true)
    for listener in [false,true] {
      let brief = dj.instructions(listener:listener,mixPoints:true,audio:true,memory:true,web:true)
      let tools = engine.tools(allowed:nil,includeWeb:true,hasMemory:true,playbackAudio:true,
                              mixPoints:true,dj:dj,listener:listener)
      let names = Set(tools.compactMap { $0["name"] as? String })
      #expect(brief.split(whereSeparator: \.isWhitespace).count < 1400)
      #expect(brief.contains("within a minute") == listener)
      #expect(brief.contains("opening pair") == listener && brief.contains("next_id") == listener)
      #expect(brief.contains("rhythm_checks") && brief.contains("one kick and one bass line"))
      #expect(brief.contains("180 seconds") == listener)
      #expect(brief.contains("explicit listener approval") == listener)
      #expect(brief.contains("mix_feedback_due") == !listener)
      for name in ["start_opening","reserve_opening","handwritten_set_notes","read_set"] {
        #expect(names.contains(name) == listener && brief.contains(name) == listener)
      }
      #expect(names.contains("set_studio") == listener)
      #expect(brief.contains("continuous_bars") && brief.contains("next_start") && brief.contains("render_beat"))
      #expect(brief.contains("check_back") && brief.contains("plan_ahead_bars"))
      #expect(brief.contains("library_coverage") && brief.contains("web search"))
      #expect(!brief.contains("set_studio") && !brief.contains("request_stems"))
      for tool in tools where tool["type"] as? String == "function" {
        let name = try #require(tool["name"] as? String)
        #expect((tool["description"] as? String)?.isEmpty == false)
        let help = try DJToolHelp.lookup(["tools":[name]],tools:tools,audio:true)
        #expect(!help.contains("Unavailable on this turn."))
      }
      let silent = try DJToolHelp.lookup(["tools":["sample_bank","review_performance","audition_transition"]],tools:tools,audio:false)
      #expect(!silent.contains("hear_key") && !silent.contains("listen:true"))
      #expect(silent.contains("No remaining audio allowance"))
    }
  }

  @Test func helpRespectsNamespaceAndLimits() throws {
    let engine = Director(provider:.openAI,model:"fixture",key:"fixture",web:false,access:.account)
    let tools = engine.tools(allowed:nil,includeWeb:false,hasMemory:false,mixPoints:true,dj:DJTurn(messages:[],playing:true))
    let answer = try DJToolHelp.lookup(["tools":["radio.groovebox","request_stems"]],tools:tools,audio:false)
    #expect(answer.contains("morph_to") && answer.contains("Unavailable on this turn."))
    for names in [[], Array(repeating:"groovebox",count:5)] {
      let issue = try DJToolHelp.lookup(["tools":names],tools:tools,audio:false)
      #expect(issue.contains("one to four"))
    }
    let legacy = engine.tools(allowed:nil,includeWeb:false,hasMemory:true)
    #expect(try !Director.json(legacy).contains("tool_help"))
  }
}
