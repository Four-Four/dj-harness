import AVFoundation
import Testing
@testable import FourFourRadio

struct PlaybackCheckTests {
  let f = PassageTests()

  @Test func matchedCopiesHaveEqualMonoLevelsAndIndependentPCM() throws {
    func clip(_ level:Float, inverted:Bool = false) throws -> ListeningComparison.Candidate {
      let p = try PerformanceWindow.buffer(frames:48000)
      for c in 0...1 {
        p.floatChannelData![c].update(repeating:inverted && c == 1 ? -level : level,count:48000)
      }
      p.frameLength = 48000
      return .init(pcm:p,label:"fixture",tracks:["id"],seconds:1)
    }
    let loud = try clip(0.2), soft = try clip(0.05)
    let copies = try ListeningComparison.match([loud,soft])
    #expect(copies[0].clip.part["audio_url"] != nil)
    #expect(copies[0].clip.part["audio_url"] as? String == copies[1].clip.part["audio_url"] as? String)
    #expect(abs(copies[0].gainDB + 12.041) < 0.01 && copies[1].gainDB == 0)
    #expect(loud.pcm.floatChannelData![0][0] == 0.2)
    #expect(throws:PlayerIssue.self) { try ListeningComparison.match([loud,clip(0.2,inverted:true)]) }
  }

  @Test func listeningChargesAllVersionsAndRetainsOnlyFullMixReferences() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let songs = try f.library(), studio = PassageStudio()
    let library = Catalog(Array(songs.values))
    let score = try DeckPassage.resolve("base",.init(parts:f.parts),songs:songs)
    studio.drafts["base"] = score
    let variants: [Object] = [["passage":"base","beat":2],
      ["passage":"base","beat":2,"edits":[["part":2,"move":["beat":3,"gain":0.2] as Object]]]]
    func compare(_ items: [Object], allowance:Int) async throws -> TransitionComparison {
      try await TransitionComparison.run(["seconds":2,"variants":items,"listen":true],studio:studio,
        library:library,active:[:],current:nil,playback:Playhead(),next:nil,firstID:1,allowance:allowance) { _ in true }
    }
    await #expect(throws:PlayerIssue.self) { try await compare(variants,allowance:3) }
    #expect(studio.drafts.count == 1)
    let result = try await compare(variants,allowance:4)
    #expect(try AudioComparison.Batch(result.clips,turn:1).seconds == 4)
    #expect(result.rows.count == 2 && result.rows.allSatisfy { $0["preview_gain_db"] != nil })
    let partial = try await compare([variants[0],["passage":"unknown","beat":1]],allowance:4)
    #expect(partial.clips.isEmpty && partial.listeningIssue != nil)
    let solo = try PartMonitor.read(["solo_parts":[1]],count:score.clips.count)
    _ = try await studio.rehearsals.take(score,beat:0,seconds:1,monitor:solo)
    let run = try #require(try await studio.runs(["base"]).first)
    #expect(run.references.count == 1 && run.references.first?.beat == 2)
  }

  @Test @MainActor func actualDeviceCompletionMatchesFractionalRehearsalAcrossDeckChange() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let songs = try f.library(), studio = PassageStudio()
    let score = try DeckPassage.resolve("check",.init(parts:f.parts),songs:songs)
    studio.drafts[score.name] = score
    _ = try await studio.rehearsals.take(score,beat:1.25,seconds:3,monitor:nil)
    let ready = try await studio.runs([score.name])
    let hardware = RouteFixture([RouteFixture.local]), mix = RecentMix()
    let output = hardware.output()
    defer { output.setPlaying(false) }
    output.setRecentMix(mix)
    output.setMixPoints(true)
    output.enqueue(score.order.compactMap { songs[$0] },replace:true,start:false,passages:ready)
    #expect(mix.verification.recent.isEmpty)
    output.setPlaying(true)
    try await f.waitFor { !mix.verification.recent.isEmpty }
    let result = try #require(mix.verification.recent.first)
    #expect(result.passage == score.name && result.beat == 1.25)
    #expect(result.residual <= -90 && result.offset == nil)
    mix.clear()
    #expect(mix.verification.recent.isEmpty)
  }

  @Test(arguments:[-0.25,1.25]) @MainActor
  func approvedPairUsesTheActualExitInsideTheBuffer(offset:Double) async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",90), b = try f.tone("b",135)
    let plan = ScheduledMix(exit:1.375,overlap:.init(delay:0,entry:1,rate:1,seconds:2,matched:true,beats:4))
    let request = try TransitionAudition.Request(["seconds":1,"offset_seconds":offset],remaining:1,
                                                 source:a,destination:b,enabled:true)
    let audition = try await TransitionAudition.render(request,from:a,to:b,live:nil,enabled:true,scheduled:plan)
    let hardware = RouteFixture([RouteFixture.local]), mix = RecentMix()
    let output = hardware.output()
    defer { output.setPlaying(false) }
    output.setRecentMix(mix)
    output.setMixPoints(true)
    output.enqueue([a,b],replace:true,start:true,auditions:[audition.take])
    try await f.waitFor { !mix.verification.recent.isEmpty }
    let result = try #require(mix.verification.recent.first)
    #expect(result.pair?.from == "a" && result.pair?.to == "b")
    #expect(result.info["passage"] == nil && result.pair?.offset == offset)
    #expect(abs(result.masterStart - (plan.exit+offset)) < 0.00005)
    #expect(result.residual <= -90)
  }

  @Test @MainActor func seekExcludesUnfinishedPairAndEarlierPreRoll() async throws {
    let source = RecentMix()
    let a = Song(id:"a",title:"A",url:f.root), b = Song(id:"b",title:"B",url:f.root)
    let head = Playhead(song:a,bpm:120)
    let half = try RecentMixTests().tone(0.1)
    let full = try PerformanceWindow.buffer(frames:48000)
    full.frameLength = 48000
    for c in 0...1 { full.floatChannelData![c].update(repeating:c == 0 ? 0.1 : -0.1,count:48000) }
    let start = PlaybackReference(from:a,to:b,offset:0,pcm:full)
    let pre = PlaybackReference(from:a,to:b,offset:-0.25,pcm:full)
    source.append(half,head:head,pair:.init(reference:start,frame:0))
    source.interrupt()
    source.append(half,head:head)
    source.interrupt()
    source.append(half,head:head,pair:.init(reference:pre,frame:0))
    source.append(half,head:head)
    source.append(half,head:head,pair:.init(reference:start,frame:0))
    source.append(half,head:head)
    try await f.waitFor { source.verification.recent.last?.masterStart == 2 }
    #expect(source.verification.recent.count == 1)
  }

  @Test func independentChannelsOffsetAndGain() throws {
    let a = try PerformanceWindow.buffer(frames:48000), b = try PerformanceWindow.buffer(frames:48000)
    a.frameLength = 48000; b.frameLength = 48000
    for c in 0...1 {
      var state: UInt32 = UInt32(c+1)
      b.floatChannelData![c].update(repeating:0,count:48000)
      for i in 0..<48000 {
        state = state &* 1664525 &+ 1013904223
        let sample = (Float(state)/Float(UInt32.max)-0.5)*0.3
        a.floatChannelData![c][i] = sample
        if i+73 < 48000 { b.floatChannelData![c][i+73] = sample/2 }
      }
    }
    let reference = PlaybackReference(.init(id:"A",beat:0,seconds:1,pcm:a,attacks:[:],layers:[:]),period:0.5)
    let result = try #require(PlaybackCheck.measure(reference,window:.init(pcm:b,start:3,ids:[],moments:[])))
    #expect(result.offset == 73 && abs(result.levelChange+6) < 0.2)
    b.floatChannelData![1].update(repeating:0,count:48000)
    #expect(PlaybackCheck.measure(reference,window:.init(pcm:b,start:3,ids:[],moments:[]))?.offset == nil)
  }
}
