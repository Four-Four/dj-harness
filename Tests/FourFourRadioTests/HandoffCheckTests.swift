import AVFoundation
import Testing
@testable import FourFourRadio

struct HandoffCheckTests {
  let fx = PassageTests()
  typealias Part = PassageDraft.Part
  typealias Move = PassageDraft.Move

  @Test func aDuckOnAnEarlierStemCannotCoverTheHandoff() throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library()
    var parts = [
      Part(deck:1,id:"a",start:0,end:12,cue_seconds:1,lead_beat:0,moves:[
        Move(beat:2,high:0.81),Move(beat:4,gain:0.84,mid:0.72),Move(beat:8,gain:0.68,low:0)]),
      Part(deck:2,id:"b",start:4,end:16,cue_seconds:2,lead_beat:8,moves:[
        Move(beat:5,gain:0.89,low:0.05),Move(beat:9,gain:1,low:1)]),
      Part(deck:4,id:"c",start:0,end:7,cue_seconds:1,stem:"instruments",duck:Duck(source:1)),
      Part(deck:3,id:"d",start:10,end:14,cue_seconds:1,stem:"instruments",duck:Duck(source:2))
    ]
    func check() throws -> [Object] {
      try DeckPassage.resolve("test",.init(parts:parts),songs:songs) { _ in ["instruments":songs["c"]!.url] }.handoffChecks
    }
    let handoff = try #require(try check().first)
    #expect(handoff["beat"] as? Double == 8)
    #expect((handoff["duck_routes"] as? [Object])?.isEmpty == true)
    let sources = try #require(handoff["possible_drum_parts_pct"] as? [Object])
    try #require(sources.count == 2)
    #expect(sources[0]["fader"] as? Int == 68 && sources[0]["low"] as? Int == 0)
    #expect(sources[0]["mid"] as? Int == 72 && sources[0]["high"] as? Int == 81)
    #expect(sources[1]["low"] as? Int == 85)
    parts[2].end = 9
    let indirect = try #require(try check().first?["duck_routes"] as? [Object])
    #expect(indirect.first?["target"] as? Int == 4)
    let base = PassageDraft(parts:parts)
    let changed = try base.edited([["part":1,"duck":["source":2,"depth_db":6]]])
    #expect(base.parts[0].duck == nil && changed.parts[0].duck?.depth_db == 6)
    parts = changed.parts
    let direct = try #require(try check().first?["duck_routes"] as? [Object])
    #expect(direct.contains { $0["target"] as? Int == 1 && $0["source"] as? Int == 2 && $0["max_reduction_db"] as? Float == 6 })
    #expect(try changed.edited([["part":1,"remove_duck":true]]).parts == base.parts)
    for row: Object in [["part":1,"duck":["source":1]],["part":1,"duck":["source":2],"remove_duck":true],
                        ["part":1,"duck":["source":2,"depth_db":32]],["part":1,"duck":["source":2,"depth":5]]] {
      #expect(throws:PlayerIssue.self) { try base.edited([row]) }
    }
    parts[0].moves?.append(Move(beat:9,gain:0))
    parts[0].moves?[2].gain = 0
    #expect(try !check().contains { $0["beat"] as? Double == 8 })
  }

  @Test func localMeasurementFindsClickThatRemainsAfterBassCutAndClearsOnMute() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    func record(_ id: String, delay: Int) throws -> Song {
      let song = try fx.tone(id,80)
      let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
      let source = try AVAudioFile(forWriting:song.url,settings:format.settings)
      let block = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:24000))
      block.frameLength = 24000
      let data = try #require(block.floatChannelData)
      for i in 0..<24000 {
        let t = Double(i-delay)/48000
        let low = 0.28*sin(2*Double.pi*70*t)*exp(-30*t)
        let top = 0.31*sin(2*Double.pi*2200*t)*exp(-120*t)
        data[0][i] = i >= delay ? Float(low+top) : 0
        data[1][i] = -data[0][i]
      }
      for _ in 0..<32 { try source.write(from:block) }
      return song
    }
    let a = try record("a",delay:0), b = try record("b",delay:1152)
    let library = Catalog([a,b])
    let studio = PassageStudio(), dj = DJTurn(messages:[],playing:true)
    let parts: [Object] = [
      ["id":"a","deck":1,"start":0,"end":12,"lead_beat":0,"cue_seconds":1,"moves":[["beat":0,"gain":0.68,"low":0]]],
      ["id":"b","deck":2,"start":2,"end":16,"lead_beat":6,"cue_seconds":1,"moves":[["beat":2,"gain":1]]]
    ]
    func run(_ tool: String,_ args: Object) async throws -> Object {
      let (raw,audio) = try await studio.perform(tool,args:args,dj:dj,library:library,active:[:],allowance:0,known:{_ in true})
      #expect(audio == nil && !raw.contains("audio_url"))
      return try #require(try JSONSerialization.jsonObject(with:Data(raw.utf8)) as? Object)
    }
    let draft = try await run("compose_passage",["parts":parts])
    let key = try #require(draft["passage"] as? String)
    #expect(draft["handoff_checks"] != nil)
    let args: Object = ["passage":key,"seconds":3,"beat":3]
    let first = try await run("check_handoff",args)
    let report = try #require(first["rendered_attacks"] as? Object)
    #expect(report["beats_with_multiple_attacks"] as? Int == 5)
    let examples = try #require(report["examples"] as? [Object])
    let timing = try #require(examples.first?["attack_ms_from_beat"] as? [String:Int])
    #expect(abs((timing["2"] ?? -300)-(timing["1"] ?? 300)-24) <= 4)
    let hearing = try await studio.perform("rehearse_passage",args:args,dj:dj,library:library,active:[:],allowance:3,known:{_ in true})
    #expect(hearing.1?.seconds == 3 && hearing.0.contains("rendered_attacks"))
    // Even a correctly routed, gentle sidechain can leave the second attack audible.
    let route: Object = ["source":1,"band":"full","depth_db":3,"hold_ms":60]
    let ducked = try await run("compose_passage",["based_on":key,"edits":[["part":2,"duck":route] as Object]])
    let another = try await run("check_handoff",["passage":try #require(ducked["passage"] as? String),"seconds":3,"beat":3])
    #expect((another["rendered_attacks"] as? Object)?["beats_with_multiple_attacks"] as? Int == 5)
    let edits: [Object] = [["part":1,"move":["beat":0,"gain":0]]]
    let revised = try await run("compose_passage",["based_on":key,"edits":edits])
    #expect(revised["handoff_checks"] == nil)
    let after = try await run("check_handoff",["passage":try #require(revised["passage"] as? String),"seconds":3,"beat":3])
    #expect((after["rendered_attacks"] as? Object)?["beats_with_multiple_attacks"] as? Int == 0)
    await #expect(throws:PlayerIssue.self) { try await run("rehearse_passage",args) }
  }
}
