// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

struct RhythmCheckTests {
  typealias Part = PassageDraft.Part
  let fixture = PassageTests()

  // Identical 120 BPM grids. One source slowly falls behind the grid in the
  // middle of the passage. Tuning the first cue cannot repair that drift.
  private func pulses(_ id: String, delay: (Int) -> Int) throws -> Song {
    let song = try fixture.tone(id,400)
    let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let file = try AVAudioFile(forWriting:song.url,settings:fmt.settings)
    let block = try #require(AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:24000))
    block.frameLength = 24000
    let ch = try #require(block.floatChannelData)
    for beat in 0..<44 {
      for c in 0..<2 { ch[c].update(repeating:0,count:24000) }
      let offset = delay(beat)*48
      for n in 0..<3840 {
        let pulse = Float(0.65*sin(Double(n)*2*Double.pi*70/48000)*exp(-Double(n)/1200))
        ch[0][offset+n] = pulse
        ch[1][offset+n] = -pulse // anti-phase stereo still has power
      }
      try file.write(from:block)
    }
    return song
  }

  @Test func checkMutedSourceThroughReplacementAndCleanControls() throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try ["a":pulses("a"){ min(210,max(0,$0-10)*8) }, "b":pulses("b"){ _ in 0 }]
    var parts = [
      Part(deck:1,id:"a",start:0,end:36,cue_seconds:1,lead_beat:0,stem_moves:[
        StemMove(stem:.drums,beat:7,gain:1),StemMove(stem:.drums,beat:8,gain:0)]),
      Part(deck:3,id:"b",start:8,end:36,cue_seconds:1,loop_beats:4,stem:"drums",
           moves:[.init(beat:8,gain:0.65)])]
    func resolve(_ source: String) throws -> DeckPassage {
      try DeckPassage.resolve("test",.init(parts:parts),songs:songs,stems:{ url in
        let drum = url == songs["a"]?.url ? songs[source]!.url : url
        return ["drums":drum,"vocals":url,"bass":url,"instruments":url]
      })
    }
    let score = try resolve("a")
    let warning = try #require(score.rhythmChecks.first)
    #expect(warning.range == 8..<36 && warning.lanes.isEmpty)
    #expect(warning.offsets.last?.beat == 28)
    #expect((warning.offsets.last?.gap ?? 0) > 140)
    #expect(score.metadata["rhythm_checks"] != nil)
    #expect(try resolve("b").rhythmChecks.isEmpty)
    parts[1].moves = [.init(beat:8,gain:0.8,low:0)]
    #expect(try resolve("a").rhythmChecks.isEmpty)
    parts[1].moves = [.init(beat:8,gain:0.8)]
    parts[1].sync = false
    #expect(try resolve("a").rhythmChecks.isEmpty)
  }

  @Test func reportBassAndDrumOverlapAwayFromLeadSwitch() throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try fixture.library()
    let a = Part(deck:1,id:"a",start:0,end:36,cue_seconds:1,lead_beat:0,
                 stem_moves:[StemMove(stem:.drums,beat:0,gain:0),StemMove(stem:.drums,beat:15,gain:0),
                             StemMove(stem:.drums,beat:16,gain:1)])
    let b = Part(deck:2,id:"b",start:0,end:16,cue_seconds:1,moves:[.init(beat:0,gain:0.7)])
    let c = Part(deck:4,id:"c",start:20,end:32,cue_seconds:1,loop_beats:4,stem:"drums",moves:[.init(beat:20,gain:0.7)])
    let score = try DeckPassage.resolve("draft",.init(parts:[a,b,c]),songs:songs,stems:{ url in
      ["drums":url,"bass":url,"vocals":url,"instruments":url]
    })
    #expect(score.rhythmChecks.map(\.lanes) == [["bass"],["drums"]])
    #expect(score.rhythmChecks.map(\.range) == [0..<16,20..<32])
    #expect(score.rhythmChecks.allSatisfy { $0.offsets.isEmpty })
    let clean = try DeckPassage.resolve("clean",.init(parts:[Part(deck:1,id:"a",start:0,end:36,cue_seconds:1,lead_beat:0)]),songs:songs)
    let changes = try clean.report(basedOn:score,full:false)
    #expect((changes["rhythm_checks"] as? [Object])?.isEmpty == true)
  }

  @Test @MainActor func unsafeInlineBatchStaysEditableAndCanBeConfirmed() async throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try ["a":pulses("a"){ _ in 135 }, "b":pulses("b"){ _ in 0 }]
    let parts = [Part(deck:1,id:"a",start:0,end:30,cue_seconds:1,lead_beat:0),
                 Part(deck:2,id:"b",start:4,end:20,cue_seconds:2,moves:[.init(beat:4,gain:0.8)])]
    let rows = try JSONSerialization.jsonObject(with:JSONEncoder().encode(parts))
    let studio = PassageStudio()
    var armed = 0
    let turn = DJTurn(messages:[],playing:true,deckControl:{ action in
      if case .armBatch = action { armed += 1 }
      return "Scheduled"
    })
    func arrange(_ section: Object) async throws -> Object {
      let json = try await studio.arrange(["sections":[section],"schedule":true],dj:turn,
        library:Catalog(Array(songs.values)),active:songs,known:{ _ in true })
      return try #require(JSONSerialization.jsonObject(with:Data(json.utf8)) as? Object)
    }
    let result = try await arrange(["parts":rows])
    #expect(armed == 0 && result["scheduled"] as? Bool == false)
    #expect(result["review_sections"] as? [Int] == [1])
    let firstSection = try #require((result["sections"] as? [Object])?.first)
    let leads = try #require(firstSection["lead_stems"] as? [Object])
    #expect(!leads.isEmpty && leads.allSatisfy { $0["ready"] is Bool })
    let key = try #require((result["use_passages"] as? [String])?.first)
    let (late,_) = try await studio.perform("check_handoff",args:["passage":key,"beat":22,"seconds":2],
      dj:turn,library:Catalog(Array(songs.values)),active:songs,allowance:0,known:{ _ in true })
    let data = try #require(JSONSerialization.jsonObject(with:Data(late.utf8)) as? Object)
    let missed = try #require(data["rhythm_check_beats_outside_excerpt"] as? [Int])
    #expect(missed.contains(4) && !missed.contains(22))
    let confirmed = try await arrange(["passage":key])
    #expect(armed == 1 && confirmed["scheduled"] as? Bool == true)
  }
}
