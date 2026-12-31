import Foundation
import Testing
@testable import FourFourRadio

struct MixPreferenceTests {
  private let first = Song(id: "a", title: "Dawn", duration: 360, url: URL(fileURLWithPath: #filePath))
  private let second = Song(id: "b", title: "Noon", duration: 300, url: URL(fileURLWithPath: #filePath))

  @Test func feedbackWaitsForMusicAndDoesNotNag() {
    var tracker = MixFeedback()
    var head = Playhead(playID: UUID(), song: first, position: 210, duration: 360)
    func due() -> [String:String]? { tracker.due(OutputState(head: head, playing: true)) }
    tracker.observe(from: Playhead(), to: head)
    #expect(due() == nil)
    var seek = head
    seek.position = 120
    tracker.observe(from: head, to: seek)
    #expect(due() == nil)
    func transition() {
      let next = head.song?.id == first.id ? second : first
      head.mix = "Phrase mix"
      head.incoming = next
      let arrived = Playhead(playID: UUID(), song: next)
      tracker.observe(from: head, to: arrived)
      head = arrived
    }
    transition()
    #expect(due()?["from"] == "Dawn" && due()?["to"] == "Noon")
    #expect(due()?["style"] == "Phrase mix")
    #expect(tracker.due(OutputState(head: head, playing: false)) == nil)
    tracker.asked()
    tracker.listenerSpoke()
    for _ in 1...3 { transition(); #expect(due() == nil) }
    transition()
    #expect(due() != nil)
    tracker.asked()
    for _ in 1...6 { transition(); #expect(due() == nil) }
    tracker.listenerSpoke()
    #expect(due() != nil)
    tracker.observe(from: head, to: Playhead(playID: UUID(), song: first))
    #expect(due() == nil)
  }

  @Test @MainActor func onlyAnApprovedPreferenceSurvivesClearStationAndRelaunch() throws {
    let id = "mix-settings-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: id))
    defer { defaults.removePersistentDomain(forName: id) }
    defaults.set(true, forKey: "folderMode")
    let station = Station(defaults: defaults)
    #expect(station.mixPreferences.ask)
    let preferences = station.mixPreferences
    preferences.ask = false
    preferences.suggest("Longer overlaps", basedOn: "")
    preferences.dismiss()
    #expect(MixPreferences(defaults).guidance.isEmpty)
    preferences.edit("Leave before the second breakdown")
    preferences.suggest("Earlier", basedOn: "")
    #expect(preferences.suggestion == nil)
    preferences.suggest("Leave earlier, use long overlaps", basedOn: preferences.guidance)
    preferences.saveSuggestion()
    station.resetSession()
    let restored = Station(defaults: defaults)
    #expect(!restored.mixPreferences.ask)
    #expect(restored.mixPreferences.guidance == "Leave earlier, use long overlaps")
    restored.mixPreferences.edit("")
    #expect(MixPreferences(defaults).guidance.isEmpty)
  }

  @Test @MainActor func answerAboutBarsCannotAuthorizeResearch() throws {
    let budget = DJResearchBudget()
    budget.propose(.ongoing)
    guard case .other = budget.interpret("yes", mixQuestionOpen: true),
          case .other = budget.interpret("16", mixQuestionOpen: true),
          case .allow(16) = budget.interpret("16 requests", mixQuestionOpen: true)
    else { Issue.record("Ambiguous mix response spent research allowance"); return }
    #expect(budget.remaining == 0)
  }

  @Test func djCanReviseTimingWithoutReplacingTracksAndAskDuringRefills() async throws {
    let guidance = "Let the first vocal finish."
    let question = "Was the switch into Dawn early enough or would you go sooner?"
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "fixture", web: false)
    var calls = 0
    director.transport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let brief = try AstraPayload.developer(body)
      #expect(brief.contains("mix earlier") && !brief.contains(guidance))
      #expect(brief.contains("16 or 32 bars") && brief.contains("mix_intents"))
      #expect(!brief.contains("find_loop_sources"))
      #expect(!(body["tools"] as? [Object] ?? []).contains { $0["name"] as? String == "audition_transition" })
      let inputs = try #require(body["input"] as? [Object])
      let context = try AstraPayload.station(inputs)
      #expect(context["saved_mix_preferences"] as? String == guidance)
      let listener = context["trigger"] as? String == "listener direction"
      #expect((context["mix_feedback_due"] != nil) == !listener)
      let fields = try #require((body["tools"] as? [Object])?.first { $0["name"] as? String == "reply" })
      #expect(try Director.json(fields).contains("mix_intents"))
      var args: Object = ["mix_question": question, "suggested_mix_preferences": "After the vocal, move on.",
        "mix_intents": [["id":"a", "play_through":120, "exit_before":220, "preferred_overlap_bars":32] as Object]]
      if !listener { args["ids"] = ["b"] }
      let block: Object = ["type":"function_call", "name":listener ? "reply" : "choose_tracks",
                           "arguments":try Director.json(args), "call_id":"selection"]
      return (try JSONSerialization.data(withJSONObject: ["output":[block]]),
              HTTPURLResponse(url:request.url!, statusCode:200, httpVersion:nil, headerFields:nil)!)
    }
    for listener in [true, false] {
      let selection = try await director.select(catalog: Catalog([first,second]), instructions: [], notes: "",
        history: [], current: first, excluded: ["a"], playback: Playhead(song: first, position: 45),
        queued: [second], listenerTurn: listener, mixPoints: true,
        dj: DJTurn(messages: [], playing: true, mixPreferences: guidance,
                   mixFeedbackDue: listener ? nil : ["from":"Night","to":"Dawn"]))
      #expect(selection.replyOnly == listener)
      #expect(selection.mixIntents["a"]?.exitBefore == 220)
      #expect(selection.mixIntents["a"]?.overlapBars == 32)
      #expect(selection.suggestedMixPreferences == (listener ? "After the vocal, move on." : nil))
      #expect(selection.mixQuestion == (listener ? nil : question))
    }
    #expect(calls == 2)
  }

  @Test(arguments:[Provider.openAI,.anthropic])
  func sharedDjBriefAndLocalChecksSurviveProviderChange(_ provider: Provider) async throws {
    let guidance = "Keep the closing records mellow."
    let bank = RadioSampleBank()
    bank.recent.append(try RecentMixTests().tone(0.15),head:Playhead(song:first,bpm:120))
    var director = Director(provider:provider,model:provider == .openAI ? "gpt-6.3-astra" : "fixture",key:"fixture",web:false)
    var received = false
    director.transport = { request in
      let body = try #require(try JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let brief: String
      let context: Object
      let payload: Object
      if provider == .openAI {
        brief = try AstraPayload.developer(body)
        context = try AstraPayload.station(try #require(body["input"] as? [Object]))
        payload = ["output":[["type":"function_call","name":"reply","call_id":"ok","arguments":"{\"message\":\"Understood\"}"]]]
      } else {
        brief = try #require(body["system"] as? String)
        let messages = try #require(body["messages"] as? [Object])
        let text = try #require(messages.first?["content"] as? String)
        context = try #require(try JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)
        let block: Object = ["type":"tool_use","name":"reply","id":"ok","input":["message":"Understood"]]
        payload = ["content":[block],"stop_reason":"tool_use"]
      }
      let names = (body["tools"] as? [Object] ?? []).compactMap { $0["name"] as? String }
      #expect(brief.prefix(600).contains("almost never simply play one track after another"))
      #expect(brief.contains("inside tracks") && !brief.contains("For a short demo or live remix"))
      let layers = try #require(context["recent_layers"] as? [Object])
      #expect(layers.first?["lead"] as? String == first.id)
      #expect(layers.first?["played_s"] as? Double == 0.5 && layers.first?["layer_s"] as? Double == 0)
      #expect(brief.contains("one kick") && brief.contains("technical faults") && brief.contains("explicitly asks"))
      #expect(brief.contains("ducking") && !brief.contains(guidance))
      #expect(names.contains("check_handoff") && !names.contains("rehearse_passage"))
      #expect(context["saved_mix_preferences"] as? String == guidance)
      received = true
      return (try JSONSerialization.data(withJSONObject:payload),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let selection = try await director.select(catalog:Catalog([first,second]),instructions:[],notes:"",history:[],
      current:first,excluded:["a"],queued:[second],listenerTurn:true,mixPoints:true,
      dj:DJTurn(messages:[],playing:true,mixPreferences:guidance,sampleBank:bank))
    #expect(received && selection.suggestedMixPreferences == nil)
  }

  @Test func rejectExpiredOrUnknownTimingAndUnsolicitedQuestions() throws {
    for id in ["a","other"] {
      #expect(throws: PlayerIssue.self) {
        try MixIntent.parse([["id":id, "exit_before":20] as Object], allowed:["a":first], playing:"a", position:21)
      }
    }
    var selection = Selection(ids: [], reason: "", notes: "", sources: [])
    selection.applyWork(["mix_question":"Another question?", "suggested_mix_preferences":"More cuts"],
      turn: DJTurn(messages: [], playing: true), listenerTurn: false)
    #expect(selection.mixQuestion == nil && selection.suggestedMixPreferences == nil)
  }
}
