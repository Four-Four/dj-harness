import Foundation
import Testing
@testable import FourFourRadio

struct PlanCheckTests {
  let f = PassageTests()

  @Test func oneLeadCanHaveLayersBeforeItsExitButCannotCoverAProtectedPassage() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    var songs = try f.library()
    songs["a"]?.mixIntent.playThrough = 14
    var parts = [f.parts[0],f.parts[3]]
    parts[0].end = 10
    let solo = try DeckPassage.resolve("return",.init(parts:parts),songs:songs)
    #expect(solo.order == ["a"])
    #expect(throws:PlayerIssue.self) { try DeckPassage.resolve("exit",.init(parts:f.parts),songs:songs) }
    songs["a"]?.mixIntent.protected = [2..<3]
    #expect(throws:PlayerIssue.self) { try solo.checkDirections(songs) }
  }

  @Test func diagnoseFinalDirectionsAndOrderTogetherWithoutReservingAnything() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let songs = try f.library(), studio = PassageStudio()
    let catalog = Catalog(Array(songs.values))
    let score = try DeckPassage.resolve("whole",.init(parts:f.parts),songs:songs)
    studio.drafts["whole"] = score
    var args: Object = ["order":["a","b","c"],"use_passages":["whole"]]
    func inspect() throws -> Object {
      try studio.checkPlan(args,library:catalog,active:[:],delivered:[:]) { _ in true }
    }
    #expect(try inspect()["compatible"] as? Bool == true)
    args["mix_intents"] = [["id":"b","enter_after":5] as Object]
    let report = try inspect()
    let issues = try #require(report["conflicts"] as? [String])
    #expect(issues.first?.contains("enter_after") == true)
    args["order"] = ["b","a","c"]
    #expect(try inspect()["compatible"] as? Bool == false)
    #expect(studio.drafts.count == 1 && score.clips[1].song.mixIntent == MixIntent())
  }

  @Test func mixedPlansCheckBothEndsAndKeepUnrelatedChoices() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let songs = try f.library()
    let score = try DeckPassage.resolve("whole",.init(parts:f.parts),songs:songs)
    let mix = ScheduledMix(exit:1,overlap:.init(delay:0,entry:0,rate:1,seconds:4,matched:true))
    let earlier = TransitionTake(from:"d",to:"a",analysed:true,mix:mix)
    let later = TransitionTake(from:"c",to:"d",analysed:true,mix:mix)
    let both = PlanCheck.inspect(scores:[score],takes:[earlier,later],songs:songs,intents:[:])
    #expect(both.issues.count == 2 && both.takes.isEmpty && both.scores.count == 1)
    let conflict = PlanCheck.inspect(scores:[],takes:[earlier,later],songs:songs,
                                     intents:["a":MixIntent(protected:[2..<4])])
    #expect(conflict.issues.count == 1 && conflict.takes.first?.from == "c")
  }

  @Test @MainActor func directorCanRepairFinalTimingBeforeCommit() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let songs = try f.library()
    let rows = try #require(JSONSerialization.jsonObject(with:JSONEncoder().encode(f.parts)) as? [Object])
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var index = 0, key = ""
    director.transport = { request in
      index += 1
      let data = try #require(request.httpBody)
      let object = try #require(JSONSerialization.jsonObject(with:data) as? Object)
      let input = try #require(object["input"] as? [Object])
      let response = input.compactMap { $0["output"] as? String }.last ?? ""
      let name: String, args: Object
      switch index {
      case 1:
        let tools = try #require(object["tools"] as? [Object])
        #expect(tools.contains { $0["name"] as? String == "check_plan" })
        name = "compose_passage"; args = ["parts":rows]
      case 2:
        let report = try #require(JSONSerialization.jsonObject(with:Data(response.utf8)) as? Object)
        key = try #require(report["passage"] as? String)
        name = "choose_tracks"
        args = ["ids":["b","c"],"use_passages":[key],"mix_intents":[["id":"a","play_through":6] as Object]]
      case 3:
        #expect(response.contains("play_through") && response.contains(key))
        name = "check_plan"
        args = ["order":["a","b","c"],"use_passages":[key],"mix_intents":[["id":"a","play_through":0.5] as Object]]
      case 4:
        #expect(response.contains("\"compatible\":true"))
        name = "choose_tracks"
        args = ["ids":["b","c"],"use_passages":[key],"mix_intents":[["id":"a","play_through":0.5] as Object]]
      default: throw PlayerIssue("Unnecessary extra model request.")
      }
      let call:Object = ["type":"function_call","name":name,"arguments":try Director.json(args),"call_id":"call\(index)"]
      let body = try JSONSerialization.data(withJSONObject:["output":[call]])
      return (body,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let pick = try await director.select(catalog:Catalog(Array(songs.values)),instructions:[],notes:"",history:[],
      current:songs["a"],excluded:["a"],queued:["b","c","d"].compactMap { songs[$0] },mixPoints:true,
      dj:DJTurn(messages:[],playing:true))
    #expect(index == 4 && pick.passages.first?.score.name == key)
    #expect(pick.mixIntents["a"]?.playThrough == 0.5)
  }
}
