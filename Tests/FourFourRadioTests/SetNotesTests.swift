import CoreGraphics
import Foundation
import Testing
@testable import FourFourRadio

struct SetNotesTests {
  let song = Song(id:"a", title:"Signal", artist:"AB", bpm:130, url:URL(fileURLWithPath:#filePath))

  @Test func presentationTracksLeadsAndLayersAcrossSeeks() throws {
    let layer = DeckMonitor.Channel(id:4,title:"Echo",artist:"CD",role:.layer,stem:"drums",loop:8,
                                    seconds:3,bands:.init(1,1,1))
    var head = Playhead(playID:UUID(),song:song)
    head.decks = DeckMonitor(channels:[
      .init(id:2,title:"Signal",artist:"AB",role:.lead,seconds:0,bands:.init(1,1,1)), layer
    ], name:"Live",beat:0,beats:16,remaining:10)
    var capture = SetCapture()
    var batch = SetCapture.Batch(generation:0)
    capture.present(Playhead(),frames:256,into:&batch)
    capture.present(head,frames:512,into:&batch)
    head.position = 60
    head.decks?.channels[1].peak = 0.3
    capture.present(head,frames:512,into:&batch)
    head.position = 0
    capture.present(head,frames:512,into:&batch)
    head.decks?.channels[1].state = .finished
    capture.present(head,frames:512,into:&batch)
    head.decks?.channels[1].state = .playing
    capture.present(head,frames:512,into:&batch)
    capture.present(Playhead(playID:UUID(),song:song),frames:512,into:&batch)
    #expect(batch.frames == 3072)
    #expect(batch.cues.map(\.deck) == [2,4,4,1])
    #expect(batch.cues.map(\.frame) == [0,512,2048,2560])
    #expect(batch.cues[1].layer && batch.cues[1].stem == "drums")
    #expect(batch.cues[1].loop == 8)
  }

  @Test @MainActor func archiveSurvivesRelaunchAndRejectsOldCallbacks() throws {
    let name = UUID().uuidString
    let d = try #require(UserDefaults(suiteName:name))
    defer { d.removePersistentDomain(forName:name) }
    let archive = SetArchive(d)
    let cue = PlayedSet.Cue(frame:0,deck:1,title:"First",artist:"AB",source:42)
    let first = SetCapture.Batch(generation:0,frames:48000,cues:[cue])
    archive.accept(first)
    archive.accept(.init(generation:0,frames:48000))
    archive.accept(first)
    let restored = SetArchive(d)
    #expect(restored.sets.first?.duration == 3)
    #expect(restored.sets.first?.cues.last?.seconds == 2)
    restored.finish()
    restored.accept(first)
    #expect(restored.sets.count == 1)
    for _ in 0..<22 {
      restored.accept(.init(generation:restored.generation,frames:48000,cues:[cue]))
      restored.finish()
    }
    #expect(SetArchive(d).sets.count == 20)
    restored.finish(clear:true)
    #expect(SetArchive(d).sets.isEmpty)
  }

  @Test @MainActor func resumeDoesNotDuplicateTheLead() throws {
    let name = UUID().uuidString
    let d = try #require(UserDefaults(suiteName:name))
    defer { d.removePersistentDomain(forName:name) }
    var cue = PlayedSet.Cue(frame:0,deck:1,title:"First",artist:"AB",source:42,playID:UUID())
    SetArchive(d).accept(.init(generation:0,frames:48000,cues:[cue]))
    let next = SetArchive(d)
    next.accept(.init(generation:0,frames:48000,cues:[cue]))
    #expect(next.sets.first?.leadCount == 1)
    cue.playID = UUID()
    next.accept(.init(generation:0,frames:48000,cues:[cue]))
    #expect(next.sets.first?.leadCount == 2)
    #expect(next.sets.first?.cues.last?.seconds == 2)
  }

  @Test func denseSetPaginatesWithoutLosingCues() throws {
    let cues = (0..<105).map { i in
      PlayedSet.Cue(frame:i/4*48000, deck:1+i%4, title:"テスト Chlär / " + String(repeating:"abc",count:30),
                    artist:"Zoë",source:0,layer:i%4 != 0)
    }
    let set = PlayedSet(frames:48000*30,cues:cues)
    let pages = SetNotebookPDF.pages(set)
    #expect(Array(pages.joined()) == Array(cues.indices))
    #expect(pages.allSatisfy { $0.count <= 18 })
    let last = try SetNotes.page(set,from:97)
    #expect(!last.contains("next_cue"))
    let json = try #require(try JSONSerialization.jsonObject(with:Data(last.utf8)) as? Object)
    #expect((json["cues"] as? [Object])?.count == 9)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
    defer { try? FileManager.default.removeItem(at:url) }
    try SetNotebookPDF.write(SetNotes(set),to:url)
    let doc = try #require(CGPDFDocument(url as CFURL))
    #expect(doc.numberOfPages == 6)
    #expect(doc.page(at:1)?.getBoxRect(.mediaBox) == CGRect(x:0,y:0,width:612,height:792))
  }

  @Test(arguments: Provider.allCases)
  func notesUsePresentedCuesAndCannotReplaceQueue(_ provider: Provider) async throws {
    let set = PlayedSet(frames:48000,cues:[.init(frame:0,deck:2,title:"Signal",artist:"AB",source:42)])
    let turn = DJTurn(messages:[ChatLine(listener:true,text:"Make handwritten set notes")],playing:true,playedSet:set)
    var director = Director(provider:provider,model:"fixture",key:"test",web:false)
    let tools = director.tools(allowed:nil,includeWeb:false,hasMemory:false,dj:turn,listener:false)
    #expect(!tools.contains { $0["name"] as? String == "read_set" })
    var step = 0
    director.transport = { request in
      step += 1
      let body = try #require(try JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let names = (body["tools"] as? [Object])?.compactMap { $0["name"] as? String } ?? []
      #expect(names.contains("read_set") && names.contains("handwritten_set_notes"))
      if step == 2 {
        let input = try Director.json(body["input"] ?? body["messages"] ?? [])
        #expect(input.contains("Signal") && input.contains("source_seconds"))
        #expect(!input.contains(#filePath))
      }
      let tool = step == 1 ? "read_set" : "handwritten_set_notes"
      let args: Object = step == 1 ? [:] : [
        "title":"After hours","notes":[["cue":1,"text":"Let the bass breathe","title":"Fake"],
          ["cue":45,"text":"Invented"]],"path":"/tmp/unused.pdf"]
      let block: Object = provider == .openAI
        ? ["type":"function_call","call_id":"c\(step)","name":tool,"arguments":try Director.json(args)]
        : ["type":"tool_use","id":"c\(step)","name":tool,"input":args]
      let data = try JSONSerialization.data(withJSONObject:[provider == .openAI ? "output" : "content":[block]])
      return (data,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let pick = try await director.select(catalog:Catalog([song]),instructions:["Make handwritten set notes"],
      notes:"Remember",history:[],current:nil,excluded:[],dj:turn)
    #expect(step == 2 && pick.replyOnly && pick.ids.isEmpty && pick.transport == nil)
    #expect(pick.notes == "Remember")
    let draft = try #require(pick.setNotes)
    #expect(draft.comments == [1:"Let the bass breathe"])
    #expect(draft.set.cues.first?.title == "Signal" && draft.set.cues.first?.deck == 2)
  }
}
