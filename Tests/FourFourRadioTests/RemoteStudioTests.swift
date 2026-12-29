// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

struct RemoteStudioTests {
  let f = PassageTests()
  let kit = GrooveboxTests()

  @Test func gapPlanIgnoresShortPausesAndClosesBeforeReentry() throws {
    let answer = PhraseAnswer(source:1,min_beats:1,fade_beats:0.125,floor:0.1)
    var key = [Float](repeating:0.2,count:256)
    for i in 32..<56 { key[i] = 0 }
    for i in 96..<192 { key[i] = 0 }
    let map = try answer.windows(key,sourceStart:0,from:0,to:8,beat:0.5)
    #expect(map.gaps == [36000..<72000,132000..<168000])
    var cursor = 0
    #expect(map.gain(15000,index:&cursor) == 0.1)
    #expect(map.gain(37500,index:&cursor) == 0.55)
    #expect(map.gain(48000,index:&cursor) == 1)
    #expect(map.gain(71999,index:&cursor) == 0.1)
    #expect(map.gain(144000,index:&cursor) == 1)
    #expect(throws:PlayerIssue.self) { try answer.windows([0.4],sourceStart:0,from:0,to:4,beat:0.5) }
  }

  @Test func mutedLeadWithGatedHitsFlagsRestsWithoutRejectingTheScore() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let studio = PassageStudio(), lib = Catalog([try f.tone("a",220)])
    let rim = try await kit.instrument(studio,["name":"Tick","patch":["voice":"rim"]])
    var lead = kit.root
    lead["moves"] = [["beat":0,"gain":0]]
    var part = kit.pad(rim.cut.key)
    let hits: [Object] = [["beat":0,"gate":0.03125],["beat":4,"gate":0.03125],["beat":5,"velocity":0]]
    part["sampler"] = ["key":rim.cut.key,"hits":hits] as Object
    let muted = try await studio.compose(["parts":[lead,part]],library:lib,active:[:],known:{_ in true})
    let gaps = muted.possibleGaps
    #expect(gaps.compactMap { $0["start_beat"] as? Double } == [0.25,4.25])
    #expect(gaps.compactMap { $0["end_beat"] as? Double } == [4,8])
    let report = PlanCheck(scores:[muted]).report
    #expect(report["compatible"] as? Bool == true && report["possible_gaps"] != nil)
    let playing = try await studio.compose(["parts":[kit.root,part]],library:lib,active:[:],known:{_ in true})
    #expect(playing.possibleGaps.isEmpty)
    #expect(PlanCheck(scores:[playing]).report["possible_gaps"] == nil)
  }

  @Test func realCallStemDrivesLayerAndSurvivesEdits() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let songs = try f.library()
    let v = try f.tone("isolated",500)
    do {
      let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
      let file = try AVAudioFile(forWriting:v.url,settings:format.settings)
      let block = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:24000))
      block.frameLength = 24000
      for b in 0..<44 {
        for i in 0..<24000 {
          let x: Float = (2..<4).contains(b) ? 0 : 0.2
          block.floatChannelData![0][i] = x
          block.floatChannelData![1][i] = -x
        }
        try file.write(from:block)
      }
    }
    let rows: [Object] = [["id":"a","deck":1,"start":0,"end":8,"cue_seconds":0,"lead_beat":0],
      ["id":"b","deck":2,"start":0,"end":8,"cue_seconds":1,"answer":["source":1]]]
    let draft = try PassageDraft.decode(rows)
    let plan = try DeckPassage.resolve("talk",draft,songs:songs,stems:{_ in ["vocals":v.url]})
    #expect(plan.clips[1].openings?.gaps == [48000..<96000])
    #expect(plan.draft.parts[1].answer?.stem_set == "original")
    let clean = try plan.draft.edited([["part":2,"remove_answer":true]])
    #expect(clean.parts[1].answer == nil)
    let mix = f.values(try PassagePlayer.excerpt(plan,beat:0,seconds:4))
    #expect(f.level(mix,at:0.3,hz:700) < 0.001)
    #expect(f.level(mix,at:1.3,hz:700) > 0.01)
    #expect(f.level(mix,at:2.2,hz:700) < 0.001)
    #expect(throws:PlayerIssue.self) { try DeckPassage.resolve("none",draft,songs:songs,stems:{_ in [:]}) }
  }

  @Test func morphTradesIndividualHitsAndReopensAtLeadTempo() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let studio = PassageStudio()
    func pattern(_ name: String, _ sound: String) async throws -> RadioSample {
      let lane: Object = ["name":"top","sound":sound,"grid":"X.xx","pan":name == "A" ? -1 : 1]
      return try await kit.instrument(studio,["name":name,"beats":4,"lanes":[lane]])
    }
    let a = try await pattern("A","rim"), b = try await pattern("B","hat")
    let args: Object = ["name":"Change","based_on":a.cut.key,"morph_to":b.cut.key,"cycles":4]
    let change = try await kit.instrument(studio,args)
    let loop = try #require(change.cut.loop)
    #expect(loop.morph?.cycles == 4 && loop.beats == 16)
    let left = try #require(loop.lanes.first?.hits), right = try #require(loop.lanes.last?.hits)
    try #require(left.count == 12 && right.count == 12)
    for i in left.indices {
      #expect(left[i].until_cycle == right[i].from_cycle)
      #expect(left[i].beat == right[i].beat)
    }
    #expect(change.frames.prefix(96000).allSatisfy { $0.y == 0 })
    #expect(change.frames.suffix(96000).allSatisfy { $0.x == 0 })
    #expect(change.frames[96000..<192000].contains { $0.y != 0 })
    #expect(change.frames[96000..<192000].contains { $0.x != 0 })
    let data = try JSONEncoder().encode(change.cut)
    let copy = try JSONDecoder().decode(RadioSampleBank.Cut.self,from:data)
    let slow = try RadioSample.instrument(copy,songs:[:],bpm:100)
    #expect(slow.frames.count == 460800 && slow.rhythm?.attacks.count == 48)
    let preview = try SampleSequence(slow,pattern:.init(key:copy.key),start:0,end:16,beat:0.6)
    #expect(preview.display(from:0,through:1024).instrument == "Morph")
    await #expect(throws:PlayerIssue.self) {
      try await studio.groovebox(args.merging(["cycles":17]) { _,n in n },library:Catalog([]),active:[:])
    }
  }

  @Test func transposeAndReplaceOnRecallKeepTimingAndEffects() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",220), lib = Catalog([a]), studio = PassageStudio()
    let old = try await kit.instrument(studio,["name":"R","patch":["voice":"rim"]])
    let new = try await kit.instrument(studio,["name":"B","patch":["voice":"snare"]])
    let sampler: Object = ["key":old.cut.key,"root":"C4","hits":[["beat":0.25,"note":"E4"] as Object],"repeat_beats":2]
    let part: Object = ["deck":5,"start":0,"end":8,"sampler":sampler,"moves":[["beat":0,"echo":0.2,"gain":0.4]]]
    let orig = try await studio.compose(["parts":[kit.root,part],"save_as":"orig"],library:lib,active:[:],known:{_ in true})
    let edit: Object = ["part":2,"transpose":-2,"sample_key":new.cut.key]
    let version = try await studio.compose(["recall":"orig","edits":[edit]],library:lib,active:[:],known:{_ in true})
    let p = version.draft.parts[1], q = try #require(p.sampler)
    #expect(q.key == new.cut.key && q.steps.first?.pitch == 2 && q.steps.first?.keep_duration == true)
    #expect(q.steps.first?.beat == 0.25 && q.repeat_beats == 2)
    #expect(p.moves == orig.draft.parts[1].moves && orig.draft.parts[1].sampler?.key == old.cut.key)
    #expect(throws:PlayerIssue.self) { try orig.draft.edited([["part":2,"transpose":10]]) }
  }

  @Test func selectedBusesMatchRenderedOutputAndExpireBeforeMaster() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let songs = try f.library(), lead = try #require(songs["a"])
    var parts = Array(f.parts.prefix(2))
    parts[1].lead_beat = nil
    parts[1].end = 6
    parts[1].shared = true
    parts[1].moves = [.init(beat:1,gain:0.45,echo:0.6)]
    let score = try DeckPassage.resolve("buses",.init(parts:parts),songs:songs)
    let run = try PassagePlayer(score)
    let mix = RecentMix(), head = Playhead(song:lead,bpm:120)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    while run.frame < run.total {
      let pcm = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4096))
      let taps = run.makeCapture(capacity:4096,lanes:run.active)
      try run.render(pcm,capture:taps)
      mix.append(pcm,head:head,score:score,capture:taps)
    }
    let master = try mix.capture("Played",at:2,beats:3)
    let summed = try mix.capture("Sum",at:2,beats:3,channels:[1,2,6])
    let wet = try mix.capture("Echo",at:2,beats:3,channels:[6])
    let layer = try mix.capture("Layer",at:2,beats:3,channels:[2])
    #expect(layer.cut.trackIDs == ["b"])
    #expect(summed.frames == master.frames && wet.peak > 0.001)
    #expect(throws:PlayerIssue.self) { try mix.capture("Bad",at:2,beats:2,channels:[3]) }
    #expect(throws:PlayerIssue.self) { try mix.capture("Bad",at:2,beats:2,channels:[2,2]) }
    let short = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:1024))
    short.frameLength = 1024
    for _ in 0..<256 { mix.append(short,head:head) }
    #expect(mix.info?["channel_ranges"] == nil)
    #expect(throws:PlayerIssue.self) { try mix.capture("Old",at:2,beats:3,channels:[1]) }
    #expect(try mix.capture("Old",at:2,beats:3).frames == master.frames)
  }

  @Test func denseToolsCompactWithoutLosingTheOriginal() throws {
    var delivery = ToolDelivery()
    let hits: [Object] = (0..<48).map { ["beat":Double($0)/12,"velocity":0.65] }
    let raw = try Director.json(["hits":hits])
    let args: Object = ["groove_key":"x"]
    let sent = delivery.compact("sample_bank",raw,args:args)
    #expect(sent.utf8.count < raw.utf8.count && delivery.read(["result":1]) == raw)
    #expect(delivery.compact("sample_bank",raw,args:args).contains("identical_to_local_result"))
    delivery.newContext()
    #expect(!delivery.compact("sample_bank",raw,args:args).contains("identical_to_local_result"))
    print("Rhythm tool bytes · \(raw.utf8.count) raw · \(sent.utf8.count) compact")
  }
}
