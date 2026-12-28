// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

struct BeatCutTests {
  let f = PassageTests()
  let studio = PassageStudio()

  func run(_ args: Object, _ song: Song, allowance: Int = 0) async throws -> (Object,AudioComparison.Passage?) {
    let (text,clip) = try await studio.samples(args,library:Catalog([song]),active:[song.id:song],
                                               allowance:allowance,known:{ $0 == song.id })
    return (try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object),clip)
  }

  @Test func nearestBeatSlicesReopenAndPlayOnFive() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",440), lead = try f.tone("lead",220)
    let args: Object = ["id":"a","name":"Cut","beats":4,"slice_beats":0.5,"start_seconds":0.33]
    let (result,clip) = try await run(args,a)
    let rows = try #require(result["slices"] as? [Object])
    #expect(clip == nil && rows.count == 8)
    #expect(result["start_seconds"] as? Double == 0.5 && result["end_seconds"] as? Double == 2.5)
    #expect(rows.compactMap { $0["slice"] as? Int } == Array(1...8))
    let saved = studio.bank.saved
    #expect(saved.map(\.start_seconds) == (0..<8).map { 0.5+Double($0)*0.25 })
    #expect(saved.allSatisfy { $0.sourceBeats == 0.5 && $0.seconds == 0.25 })
    let data = try JSONEncoder().encode(saved)
    let bank = RadioSampleBank(try JSONDecoder().decode([RadioSampleBank.Cut].self,from:data))
    let again = PassageStudio(bank:bank)
    let lib = Catalog([a,lead])
    let key = try #require(rows[2]["key"] as? String)
    let reopened = try await again.pad(key,library:lib,active:[:])
    #expect(reopened.frames == studio.pads[key]?.frames)
    let parts: [Object] = [["id":"lead","deck":1,"start":0,"end":8,"cue_seconds":0,"lead_beat":0],
      ["deck":5,"start":0,"end":8,"sampler":["key":key,"repeat_beats":0.5] as Object]]
    let score = try await again.compose(["parts":parts],library:lib,active:[:],known:{ $0 == "lead" })
    #expect(score.clips[1].sample?.cut == saved[2])
    #expect(score.tuningChecks.isEmpty)
    _ = try await run(args,a)
    #expect(studio.bank.saved == saved)
  }

  @Test(arguments:[false,true]) @MainActor
  func directorReceivesAllKeysAndOnlyTheRequestedRepeatAudio(compact: Bool) async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let song = try f.tone("pad",440), lead = try f.tone("lead",220)
    let bank = RadioSampleBank()
    var engine = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var turn = 0, key = "", set = ""
    engine.transport = { request in
      turn += 1
      let data = try #require(request.httpBody)
      let body = try #require(try JSONSerialization.jsonObject(with:data) as? Object)
      let inputs = try #require(body["input"] as? [Object])
      let audio = inputs.flatMap { $0["content"] as? [Object] ?? [] }.compactMap { $0["audio_url"] as? String }
      func result() throws -> Object {
        let raw = try #require(inputs.compactMap { $0["output"] as? String }.last)
        return try #require(JSONSerialization.jsonObject(with:Data(raw.utf8)) as? Object)
      }
      var args: Object, name = "sample_bank"
      switch turn {
      case 1:
        args = ["id":song.id,"name":"Pads","start_seconds":0.4,"beats":8,"slice_beats":0.5]
      case 2:
        #expect(audio.isEmpty)
        let answer = try result()
        set = try #require(answer["slice_set"] as? String)
        let keys: [String]
        if compact {
          let table = try #require(answer["slices"] as? Object)
          let columns = try #require(table["columns"] as? [String])
          let column = try #require(columns.firstIndex(of:"key"))
          let rows = try #require(table["rows"] as? [[Any]])
          keys = rows.compactMap { $0[column] as? String }
        } else {
          let rows = try #require(answer["slices"] as? [Object])
          keys = rows.compactMap { $0["key"] as? String }
        }
        try #require(keys.count == 16)
        #expect(keys == bank.saved.map(\.key))
        key = keys[12]
        args = ["check_key":key,"bpm":120,"repeat_beats":0.5]
      case 3:
        #expect(audio.isEmpty)
        let repeatInfo = try #require(try result()["repeat"] as? Object)
        #expect(repeatInfo["gap_ms"] as? Double == 0)
        args = ["hear_key":key,"bpm":120,"repeat_beats":0.5]
      case 4:
        #expect(audio.count == 1)
        #expect(try result()["seconds_left"] as? Int == 0)
        name = "groovebox"
        let edits: [Object] = [["name":"Reorder","sound":set,"order":[1,2,0,-4,6,6,8,12]],
                               ["name":"Tick","sound":"hat","grid":"..x."],
                               ["name":"Borrow","sound":"rim","groove":["key":key]]]
        args = ["name":"Reprise","beats":4,"lanes":edits]
      case 5:
        #expect(audio.isEmpty)
        key = try #require(try result()["key"] as? String)
        args = ["check_key":key,"solo_lanes":["Reorder"],"bpm":124]
      case 6:
        #expect(audio.isEmpty)
        #expect(try result()["monitored_lanes"] as? [String] == ["Reorder"])
        name = "reply"
        args = ["message":"Ready"]
      default: throw PlayerIssue("Unexpected test request.")
      }
      let call: Object = ["type":"function_call","name":name,"arguments":try Director.json(args),"call_id":"pad-\(turn)"]
      let reply: Object = ["output":[call],"usage":["input_tokens":1000,"output_tokens":100]]
      let response = try JSONSerialization.data(withJSONObject:reply)
      return (response,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let domain = "dj-pad-fixture-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:domain))
    defer { defaults.removePersistentDomain(forName:domain) }
    let ledger = DJSpending(defaults)
    ledger.configure(.openAI,engine.model,.apiKey)
    let dj = DJTurn(messages:[],playing:true,spending:compact ? ledger : nil,
                    deckControl:{ _ in "Validated" },sampleBank:bank)
    let result = try await engine.select(catalog:Catalog([lead,song]),instructions:[],notes:"",history:[song.id],
      current:lead,excluded:[lead.id,song.id],queued:[],clipSeconds:1,mixPoints:true,dj:dj)
    #expect(result.replyOnly && turn == 6)
    #expect(bank.saved.last?.loop?.lanes.first?.sound == set)
    #expect(bank.saved.last?.loop?.lanes.last?.borrowed?.band == .full)
  }

  @Test func tempoChangeAndFractionalGridUseLocalBeatLengths() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    var a = try f.tone("a",440)
    a.tempoMarks = [(0,120,1),(1,100,3)]
    let plan = try BeatCuts(a,start:0.31,beats:2,sliceBeats:0.5)
    #expect(plan.times == [0.5,0.75,1,1.3,1.6])
    a.tempoMarks = [(0,127,1)]
    let odd = try BeatCuts(a,start:0,beats:4,sliceBeats:0.25)
    let group = try odd.read(a,name:"odd",stem:nil,set:nil)
    let full = try RadioSample.read(a,name:"all",stem:nil,start:0,seconds:4*60/127,sourceBeats:4)
    #expect(group.cuts.flatMap(\.frames) == full.frames)
    a.tempoMarks = []
    a.analysis = nil
    let estimate = try BeatCuts(a,start:0.33,beats:1.5,sliceBeats:0.5)
    #expect(abs(estimate.times[3]-1.08) < 0.000001)
    #expect(estimate.timing.contains("estimated"))
  }

  @Test func sparseSlicesKeepTheirNumberAndFailedBatchesSaveNothing() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    var a = try f.tone("sparse",440)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:44100,channels:1))
    let block = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:22050))
    block.frameLength = 22050
    let samples = try #require(block.floatChannelData)
    do {
      let file = try AVAudioFile(forWriting:a.url,settings:format.settings)
      for n in 1...4 {
        for i in 0..<22050 { samples[0][i] = n % 2 == 0 ? 0 : 0.4 }
        try file.write(from:block)
      }
    }
    a.mixIntent.protected = [2.6..<3.2]
    // The grid extends beyond EOF. The first four reads succeed, then
    // the fifth fails. No earlier slices may become visible to the DJ.
    let spec: Object = ["id":a.id,"name":"Sparse","start_seconds":0,"slice_beats":1]
    await #expect(throws:PlayerIssue.self) { try await run(spec.merging(["beats":5]) { _,v in v },a) }
    #expect(studio.bank.saved.isEmpty && studio.pads.isEmpty)
    let (result,_) = try await run(spec.merging(["beats":4]) { _,v in v },a)
    let pads = try #require(result["slices"] as? [Object])
    #expect(pads.compactMap { $0["slice"] as? Int } == [1,3])
    #expect(result["skipped_silent_slices"] as? [Int] == [2,4])
    #expect(studio.bank.saved.map(\.name) == ["Sparse 1","Sparse 3"])
    #expect(studio.pads.values.allSatisfy { $0.frames.count == 24000 })
  }

  @Test func protectAfterSnappingAndRecheckSavedCuts() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    var a = try f.tone("a",440)
    let args: Object = ["id":"a","name":"Pad","start_seconds":0.67,"beats":4,"slice_beats":1]
    a.mixIntent.protected = [0.5..<0.6]
    await #expect(throws:PlayerIssue.self) { try await run(args,a) }
    #expect(studio.bank.saved.isEmpty && studio.pads.isEmpty)
    a.mixIntent.protected = [2.5..<3]
    _ = try await run(args,a)
    let key = try #require(studio.bank.saved.last?.key)
    a.mixIntent.protected = [2.2..<3]
    for req: Object in [["hear_key":key],["check_key":key],["groove_key":key,"bpm":120]] {
      await #expect(throws:PlayerIssue.self) { try await run(req,a,allowance:5) }
    }
    #expect(studio.bank.saved.count == 4)
  }

  @Test func rejectInvalidBatchesAndLeaveExactCutsAlone() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",440)
    let base: Object = ["name":"Pad","id":"a","start_seconds":0.33]
    for spec: Object in [["beats":0],["beats":4,"slice_beats":0.75],["beats":4,"slice_beats":0.1],
                         ["beats":8,"slice_beats":0.25],["beats":20],["seconds":1,"beats":1],
                         ["beats":8,"start_seconds":21],["slice_beats":1,"seconds":1]] {
      await #expect(throws:PlayerIssue.self) { try await run(base.merging(spec) { _,b in b },a) }
    }
    #expect(studio.bank.saved.isEmpty)
    let (exact,_) = try await run(base.merging(["seconds":0.43]) { _,b in b },a)
    #expect(exact["start_seconds"] as? Double == 0.33 && exact["source_beats"] == nil)
    let legacy = try JSONEncoder().encode(studio.bank.saved)
    let old = try JSONDecoder().decode([RadioSampleBank.Cut].self,from:legacy)
    #expect(old.first?.sourceBeats == nil && old == studio.bank.saved)
  }

  @Test func timingAndRepeatPreviewMatchTheLiveSequence() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",440)
    let (saved,_) = try await run(["id":"a","name":"Loop","beats":4,"start_seconds":0.1],a)
    let key = try #require(saved["key"] as? String)
    let pad = try #require(studio.pads[key])
    let (local,none) = try await run(["check_key":key,"bpm":125,"repeat_beats":4],a)
    let timing = try #require(local["repeat"] as? Object)
    #expect(none == nil && timing["cut_off_ms"] as? Double == 80)
    let pattern = SamplePattern(key:key,repeat_beats:4)
    #expect(pattern.concern(pad.cut,bpm:125)?["fit"] != nil)
    #expect(pattern.concern(pad.cut,bpm:120) == nil)
    let (slow,_) = try await run(["check_key":key,"bpm":100,"repeat_beats":4],a)
    #expect((slow["repeat"] as? Object)?["gap_ms"] as? Double == 400)
    let args: Object = ["hear_key":key,"bpm":125,"hit":["beat":0,"duration_beats":4],"repeat_beats":4]
    await #expect(throws:PlayerIssue.self) { try await run(args,a,allowance:1) }
    let (fit,clip) = try await run(args,a,allowance:3)
    #expect((fit["repeat"] as? Object)?["cut_off_ms"] as? Double == 0)
    #expect(fit["seconds_left"] as? Int == 1 && clip?.seconds == 2)
    #expect(clip?.trackIDs == ["a"])
    let hit = SamplePattern.Hit(beat:0,reverse:true,duration_beats:4)
    let test = try pad.audition(hit,root:nil,bpm:127,repeatBeats:4).0
    let live = try SampleSequence(pad,pattern:.init(key:key,hits:[hit],repeat_beats:4),
                                  start:0,end:16,beat:60/127)
    let boundary = try #require(live.attacks.dropFirst().first)
    #expect(test.frames.count == 96000)
    #expect(test.frames.elementsEqual((boundary-48000..<boundary+48000).map(live.sample)))
    #expect(studio.pads[key]?.frames == pad.frames)
    for bad: Object in [["check_key":key,"repeat_beats":2],["check_key":key,"bpm":100,"repeat_beats":0],
                        ["hear_key":key,"bpm":100,"repeat_beats":1,"seconds":1]] {
      await #expect(throws:PlayerIssue.self) { try await run(bad,a,allowance:4) }
    }
  }
}
