// SPDX-License-Identifier: MIT
import Foundation
import Testing
@testable import FourFourRadio

struct LiveChatAndTimbreTests {
  @Test @MainActor func chatRemindersReuseExistingRequestsAndDeferToTheListener() {
    var text = [String]()
    let box = ListenerInbox { text.append($0); return true }
    let now = Date()
    #expect(!box.chatDue(at:now))
    #expect(box.chatDue(at:now+61))
    #expect(!box.chatDue(at:now+90))
    box.posted("A timed line",at:now+175)
    #expect(!box.chatDue(at:now+185))
    #expect(box.chatDue(at:now+240))
    box.add("What is the vocal?")
    _ = box.post("Out of date.")
    #expect(text.isEmpty)
    #expect(box.take() == "What is the vocal?")
    _ = box.post("   A loop from the opening record.    ")
    _ = box.post(String(repeating:"a",count:401))
    #expect(text == ["A loop from the opening record."])
    #expect(!ListenerInbox().chatDue(at:now+600))
  }

  @Test @MainActor func lastActionSurvivesToolOutputAndDoesNotCarryIntoNextSet() {
    let log = DirectorLog()
    let send = log.begin(model:"test")
    send(.init(1,"test","groovebox","Test"))
    send(.init(1,RadioIdentity.title,"groovebox","{}"))
    send(.init(2,RadioIdentity.title,"Audio attachment","Clip"))
    #expect(log.latestAction == "Drum machine")
    send(.init(2,"test","arrange_set","Test"))
    #expect(log.latestAction == "Arranging sections")
    log.end("Done")
    _ = log.begin(model:"another")
    send(.init(3,"test","deck_status","Outdated"))
    #expect(log.latestAction == nil && log.replies == 0)
  }

  @Test func stockKeysAndPitchedTomFiguresNeverEnterTheBank() async throws {
    let studio = PassageStudio(), kit = GrooveboxTests()
    let list = try await studio.groovebox([:],library:Catalog([]),active:[:])
    #expect(!list.contains("bell") && !list.contains("tone"))
    for voice in ["tone","bell"] {
      await #expect(throws:PlayerIssue.self) {
        try await kit.instrument(studio,["name":"Blocked","patch":["voice":voice]])
      }
      let lane: Object = ["name":"keys","sound":voice,"grid":"X..."]
      await #expect(throws:PlayerIssue.self) {
        try await kit.instrument(studio,["name":"Blocked","lanes":[lane]])
      }
    }
    let hits: [Object] = [["beat":0,"pitch":4],["beat":1,"pitch":1],["beat":2,"pitch":6]]
    let tom: Object = ["name":"skin","sound":"tom","hits":hits]
    await #expect(throws:PlayerIssue.self) {
      try await kit.instrument(studio,["name":"Blocked","lanes":[tom]])
    }
    #expect(studio.bank.saved.isEmpty)
    for voice in DrumPatch.percussion {
      let patch = DrumPatch(voice:voice)
      try patch.checkTimbre(patch.render())
    }
    let valid = try await kit.instrument(studio,["name":"Dry","lanes":[["name":"top","sound":"shaker","grid":"..x."]]])
    #expect(valid.peak > 0 && studio.bank.saved.count == 1)
  }

  @Test func checksCustomAudioAndLegacyPadReplay() throws {
    let data = Data((0..<160).flatMap { _ in [UInt8(0),64,0,192] })
    let raw = DrumPatch(pcm16:data.base64EncodedString(),sample_rate:8000)
    #expect(throws:PlayerIssue.self) { try RadioSample.patch(raw,name:"PCM",key:"legacy") }
    let disguised = DrumPatch(voice:.snare,hz:660,start_hz:660,decay_ms:900,noise:0)
    #expect(throws:PlayerIssue.self) { try RadioSample.patch(disguised,name:"Bleep",key:"legacy") }
    let tone = DrumPatch(voice:.tone)
    let saved = RadioSampleBank.Cut(key:"prior",name:"Prior",id:"prior",stem:nil,start_seconds:0,
      seconds:0.6,modified:nil,size:nil,title:"Legacy",artist:"Sampler",patch:tone)
    #expect(throws:PlayerIssue.self) { try RadioSample.instrument(saved,songs:[:]) }
    let sequence = SamplePattern(key:"prior",hits:[.init(beat:0,note:"C4"),.init(beat:1,note:"F4")],root:"C4")
    #expect(throws:PlayerIssue.self) { try DrumPatch(voice:.tom).checkSteps(sequence) }
  }
}
