// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

struct SliceLaneTests {
  let f = PassageTests()
  let groove = GrooveboxTests()

  func prepare(_ studio: PassageStudio, _ song: Song) async throws -> String {
    let args: Object = ["id":song.id,"name":"Phrase","beats":8,"slice_beats":0.5,"start_seconds":0.1]
    let (raw,clip) = try await studio.samples(args,library:Catalog([song]),active:[:],allowance:0,known:{ _ in true })
    #expect(clip == nil)
    let result = try #require(JSONSerialization.jsonObject(with:Data(raw.utf8)) as? Object)
    return try #require(result["slice_set"] as? String)
  }

  func lane(_ set: String, _ order: [Int]) -> Object {
    ["sound":set,"name":"line","order":order,"gain":1]
  }

  @Test func restReverseRetriggerAndDisplayFollowTheSameClock() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("source",439), lib = Catalog([a]), studio = PassageStudio()
    let set = try await prepare(studio,a)
    let original = studio.bank.saved
    let order = [3,0,-6,-5,3,3,2,1]
    let result = try await groove.instrument(studio,["name":"Order","lanes":[lane(set,order)]],lib)
    #expect(result.cut.loop?.sources.count == 5)
    #expect(result.frames[12000..<24000].allSatisfy { $0 == .zero })
    let first = try #require(studio.pads[original[2].key])
    #expect(result.frames[300] == first.frames[300])
    #expect(result.frames[48300] == first.frames[300])
    #expect(result.frames[60300] == first.frames[300])
    let sixth = try #require(studio.pads[original[5].key])
    let fifth = try #require(studio.pads[original[4].key])
    #expect(result.frames[24300] == sixth.frames[11999-300])
    #expect(result.frames[36300] == fifth.frames[11999-300])
    let sequence = try SampleSequence(result,pattern:.init(key:result.cut.key,repeat_beats:4),start:0,end:8,beat:0.5)
    for step in 0..<16 {
      let frame = step*12000+200
      _ = sequence.sample(frame)
      let state = sequence.display(from:frame-32,through:frame+1)
      #expect(state.slice == order[step%8] && state.sliceLane == "line")
    }
    let reverse = try SampleSequence(result,pattern:.init(key:result.cut.key,hits:[.init(beat:0,reverse:true)]),
                                     start:0,end:4,beat:0.5)
    _ = reverse.sample(200)
    #expect(reverse.display(from:0,through:201).slice == -1)
  }

  @Test func leadTempoUsesOriginalCutsAndNativeOptionLeavesRoom() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",220,bpm:100), b = try f.tone("b",440), lib = Catalog([a,b])
    let studio = PassageStudio(), set = try await prepare(studio,b)
    let phrase = lane(set,[1,0,2,0])
    let fitted = try await groove.instrument(studio,["name":"Fit","lanes":[phrase]],lib)
    let score = try await studio.compose(["parts":[groove.root,groove.pad(fitted.cut.key)]],
                                         library:lib,active:[:],known:{ _ in true })
    let slower = try #require(score.clips[1].sample)
    #expect(slower.frames.count == 115200 && fitted.frames.count == 96000)
    #expect(slower.rhythm?.attacks == [0,28800,57600,86400])
    #expect(slower.frames[12500..<13900].contains { abs($0.x) > 0.15 })
    #expect(slower.frames[14400..<28800].allSatisfy { $0 == .zero })
    let x = slower.frames.map(\.x)
    let crosses = (301..<13500).filter { x[$0-1] <= 0 && x[$0] > 0 }
    try #require(crosses.count > 1)
    let pitch = 48000*Double(crosses.count-1)/Double(crosses[crosses.count-1]-crosses[0])
    #expect(abs(pitch-440) < 1.5)
    var native = phrase
    native["fit"] = false
    let variant = try await groove.instrument(studio,["based_on":fitted.cut.key,"bpm":100,"lanes":[native]],lib)
    #expect(variant.frames[12000..<28800].allSatisfy { $0 == .zero })
    #expect(fitted.cut.loop?.lanes.first?.fit == nil)
    let (_,clip) = try await studio.samples(["hear_key":fitted.cut.key,"bpm":100],library:lib,active:[:],
                                             allowance:3,known:{ _ in true })
    #expect(clip?.seconds == 3 && clip?.trackIDs == ["b"])
  }

  @Test func recallUsesOnlyThePlayedSourcesAndRechecksDirections() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("src",338), lib = Catalog([a]), studio = PassageStudio()
    let set = try await prepare(studio,a)
    let result = try await groove.instrument(studio,["name":"Recall","lanes":[lane(set,[2,1,0,1])]],lib)
    let data = try JSONEncoder().encode([result.cut])
    let bank = RadioSampleBank(try JSONDecoder().decode([RadioSampleBank.Cut].self,from:data))
    let fresh = PassageStudio(bank:bank)
    #expect(bank.saved.count == 1 && result.cut.loop?.sources.count == 2)
    var limited = a
    limited.mixIntent.protected = [0.5..<2]
    let copy = try await fresh.pad(result.cut.key,library:lib,active:[a.id:limited])
    #expect(copy.frames.elementsEqual(result.frames))
    let replacement = try await groove.instrument(fresh,["based_on":copy.cut.key,"lanes":[lane(set,[-1,2])]],lib)
    #expect(replacement.cut.loop?.lanes[0].order == [-1,2])
    #expect(copy.cut.loop?.lanes[0].order == [2,1,0,1])
    limited.mixIntent.protected = [0.1..<0.2]
    await #expect(throws:PlayerIssue.self) {
      try await fresh.pad(result.cut.key,library:lib,active:[a.id:limited])
    }
    await #expect(throws:PlayerIssue.self) {
      try await fresh.groovebox(["based_on":copy.cut.key,"bpm":123],library:lib,active:[a.id:limited])
    }
    try FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSince1970:31)],ofItemAtPath:a.url.path)
    await #expect(throws:PlayerIssue.self) {
      try await PassageStudio(bank:bank).pad(result.cut.key,library:lib,active:[:])
    }
  }

  @Test func soloPreservesChokesLevelAndOnlyCreditsTheSelectedLane() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",500), b = try f.tone("b",300), lib = Catalog([a,b]), studio = PassageStudio()
    let set = try await prepare(studio,a), other = try await prepare(studio,b)
    var first = lane(set,[1,0]), second = lane(other,[0,1])
    first["choke"] = "group"
    first["step_beats"] = 0.5
    second["name"] = "interrupt"
    second["step_beats"] = 0.25
    second["choke"] = "group"
    second["order"] = [0,2,0,0]
    let tight = try await groove.instrument(studio,["name":"Tight","lanes":[first,second]],lib)
    do {
      _ = try await studio.samples(["check_key":tight.cut.key,"bpm":125],library:lib,
                                   active:[:],allowance:0,known:{ _ in true })
      Issue.record("Changing the clock must recheck the stretch limit.")
    } catch let issue as PlayerIssue {
      #expect(issue.localizedDescription.contains("interrupt") && issue.localizedDescription.contains("fit:false"))
    }
    second["fit"] = false
    let kit = try await groove.instrument(studio,["name":"Call","lanes":[first,second]],lib)
    let loop = try #require(kit.cut.loop)
    let solo = try #require(try LaneMonitor.read(["solo_lanes":["line"]],loop:loop))
    let mute = try #require(try LaneMonitor.read(["mute_lanes":["interrupt"]],loop:loop))
    #expect(solo.names == mute.names && solo.trackIDs == ["a"])
    let printed = try RadioSample.instrument(kit.cut,songs:lib.byID,monitor:solo)
    #expect(printed.frames[1000].x != 0)
    #expect(printed.frames[6000..<24000].allSatisfy { $0 == .zero })
    #expect(kit.frames[6200..<11900].contains { abs($0.x) > 0.01 })
    let local = try await studio.samples(["check_key":kit.cut.key,"mute_lanes":["interrupt"]],
      library:lib,active:[:],allowance:0,known:{_ in true})
    #expect(local.1 == nil && local.0.contains("monitored_lanes"))
    let (_,clip) = try await studio.samples(["hear_key":kit.cut.key,"solo_lanes":["line"],"bpm":125],
      library:lib,active:[:],allowance:2,known:{_ in true})
    #expect(clip?.trackIDs == ["a"] && clip?.seconds == 2)
    #expect(studio.pads[kit.cut.key]?.frames == kit.frames)
    let invalid: [Object] = [["solo_lanes":[] as [String]],["solo_lanes":["missing"]],
      ["solo_lanes":["line","line"]],["mute_lanes":["line","interrupt"]],
      ["solo_lanes":["line"],"mute_lanes":["interrupt"]]]
    for args in invalid {
      #expect(throws:PlayerIssue.self) { try LaneMonitor.read(args,loop:loop) }
    }
    #expect(throws:PlayerIssue.self) { try LaneMonitor.read(["solo_lanes":["line"]],loop:nil) }
  }

  @Test func complementarySolosReconstructANormalizedPattern() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("dense",340), lib = Catalog([a]), studio = PassageStudio()
    let set = try await prepare(studio,a)
    let lanes: [Object] = (1...6).map { i in
      ["name":"copy\(i)","sound":set,"order":[1,2],"gain":1]
    }
    let kit = try await groove.instrument(studio,["name":"Loud","lanes":lanes],lib)
    #expect(kit.peak == 0.88)
    let one = try #require(try LaneMonitor.read(["solo_lanes":["copy1"]],loop:kit.cut.loop))
    let rest = try #require(try LaneMonitor.read(["mute_lanes":["copy1"]],loop:kit.cut.loop))
    let x = try RadioSample.instrument(kit.cut,songs:lib.byID,monitor:one)
    let y = try RadioSample.instrument(kit.cut,songs:lib.byID,monitor:rest)
    var err: Float = 0
    for i in kit.frames.indices {
      let diff = kit.frames[i]-x.frames[i]-y.frames[i]
      err = max(err,abs(diff.x),abs(diff.y))
    }
    #expect(err < 0.000001)
  }

  @Test func invalidOrdersAreRejectedBeforePublishing() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("source",440), lib = Catalog([a]), studio = PassageStudio()
    let set = try await prepare(studio,a)
    let prior = studio.bank.saved
    let bad: [Object] = [["order":[] as [Int]],["order":[0,0]],["order":[17]],["order":[Int.min]],
      ["order":[1.5]],["sound":"unknown"],["sound":prior[0].key],["order":Array(1...16)],
      ["order":Array(repeating:1,count:65)],["step_beats":0.01],["grid":"x..."],
      ["hits":[["beat":0]]],["root":"C4"],["repeat_beats":1],["step_beats":0.125]]
    for fields in bad {
      let l = lane(set,[1,2,3,4]).merging(fields) { _,v in v }
      await #expect(throws:PlayerIssue.self) {
        try await studio.groovebox(["name":"Invalid","lanes":[l]],library:lib,active:[:])
      }
    }
    #expect(studio.bank.saved == prior)
  }

  @Test func millisecondBeatRoundingKeepsSustainedNotesContinuous() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    for bpm in [126.0,127,128,132] {
      let song = try f.tone("rounded\(bpm)",440,bpm:bpm), studio = PassageStudio()
      let set = try await prepare(studio,song)
      let args: Object = ["name":"Held","beats":8,"bpm":bpm,"lanes":[lane(set,Array(1...16))]]
      let result = try await groove.instrument(studio,args,Catalog([song]))
      #expect(result.rhythm?.attacks == [0])
      #expect(result.rhythm?.slices.count == 16)
    }
    // An actual tempo change still has to be fitted as two runs.
    var song = try f.tone("tempo",440)
    song.tempoMarks = [(0,120,1),(2,100,1)]
    let studio = PassageStudio(), set = try await prepare(studio,song)
    let args: Object = ["name":"Change","beats":8,"bpm":120,"lanes":[lane(set,Array(1...16))]]
    let result = try await groove.instrument(studio,args,Catalog([song]))
    #expect(result.rhythm?.attacks == [0,96000])
  }

  @Test func sixteenCutsUseOneLaneAndLeaveContinuousAudioIntact() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("source",437), lib = Catalog([a]), studio = PassageStudio()
    let set = try await prepare(studio,a)
    let saved = studio.bank.saved
    #expect(try await prepare(studio,a) == set)
    #expect(studio.bank.saved == saved)
    let args: Object = ["name":"Through","beats":8,"lanes":[lane(set,Array(1...16))]]
    let result = try await groove.instrument(studio,args,lib)
    #expect(result.cut.loop?.lanes.count == 1 && result.cut.loop?.sources.count == 16)
    #expect(result.frames.count == 192000)
    // A straight run should have only the outer envelope. A separate
    // attack ramp for every cell would dip at each half beat.
    let original = try RadioSample.read(a,name:"reference",stem:nil,start:0,seconds:4)
    #expect(result.frames[48..<191900].elementsEqual(original.frames[48..<191900]))
  }
}
