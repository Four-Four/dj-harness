import AVFoundation
import Testing
@testable import FourFourRadio

struct ReviewRegressionTests {
  @Test func failedAuditionChoiceCanBeRetriedInClaude() async throws {
    let song = Song(id:"a",title:"Test",url:URL(fileURLWithPath:"/fixture/a.wav"))
    var director = Director(provider:.anthropic,model:"fixture",key:"local",web:false)
    var calls = 0
    director.transport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let messages = try #require(body["messages"] as? [Object])
      if calls > 1 {
        let results = messages.compactMap { $0["content"] as? [Object] }.flatMap { $0 }
        let result = try #require(results.first { $0["tool_use_id"] as? String == "bad" })
        #expect(result["type"] as? String == "tool_result")
        #expect((result["content"] as? String)?.contains("audition ID") == true)
      }
      let input: Object = calls == 1 ? ["use_auditions":["expired"]] : ["message":"Done"]
      let block: Object = ["type":"tool_use","name":"reply","id":calls == 1 ? "bad":"good","input":input]
      return (try JSONSerialization.data(withJSONObject:["content":[block],"stop_reason":"tool_use"]),
        HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let result = try await director.select(catalog:Catalog([song]),instructions:["Check the mix"],
      notes:"",history:[],current:song,excluded:[],mixPoints:true,dj:DJTurn(messages:[],playing:true))
    #expect(calls == 2 && result.reason == "Done")
  }

  @Test func reviewNeverSubstitutesOtherAudio() async throws {
    let fixture = PassageTests()
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let song = try fixture.tone("a",220), library = Catalog([song])
    let studio = PassageStudio()
    let score = try DeckPassage.resolve("unplayed",.init(parts:[
      .init(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0)]),songs:library.byID)
    studio.drafts[score.name] = score
    let audio = try PassagePlayer.excerpt(score,beat:0,seconds:2)
    studio.bank.recent.append(audio,head:Playhead(song:song,bpm:120))
    let requests: [Object] = [
      ["seconds":1,"passage":"unplayed","beat":0,"listen":true],
      ["seconds":1,"recording":123,"listen":true],
      ["seconds":1,"start_seconds":"120","listen":true],
      ["seconds":1,"listen":NSNumber(value:1)],
      ["seconds":"1","listen":true]
    ]
    for request in requests {
      await #expect(throws:PlayerIssue.self) {
        _ = try await studio.performanceReview(request,library:library,allowance:5,takes:[:])
      }
    }
    let reference: Object = ["seconds":1,"passage":"unplayed","start_seconds":0,"beat":0]
    let valid = try await studio.performanceReview(reference,library:library,allowance:0,takes:[:])
    #expect(valid.0.contains("difference_rms_dbfs") && valid.1 == nil)
  }

  @Test func reviewIncludesTheEndOfLongerChanges() throws {
    let moments = (0..<24).map { PerformanceMoment(Double($0)/2,["track\($0)"],nil,nil) }
    let pcm = try PerformanceWindow.buffer(frames:48000)
    for c in 0..<2 { pcm.floatChannelData![c].initialize(repeating:0,count:48000) }
    let report = try PerformanceWindow(pcm:pcm,start:0,ids:[],moments:moments).report(reference:nil)
    let controls = try #require(report["controls"] as? [Object])
    #expect(controls.count == 12)
    #expect(controls.first?["time"] as? Double == 0 && controls.last?["time"] as? Double == 11.5)
  }
}

extension ReviewRegressionTests {
  @Test func corruptPassageMeasurementsAreRebuilt() throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    let song = try f.tone("test",220)
    let cache = f.root.appendingPathComponent("cache")
    let index = PassageIndex()
    #expect(try index.load(song,cache:cache,cachedOnly:false))
    let saved = try #require(index.records[song.id])
    let file = try #require(FileManager.default.contentsOfDirectory(at:cache,includingPropertiesForKeys:nil).first)
    var rows = saved.rows
    rows[0].low = .nan
    let bad = PassageIndex.Record(source:saved.source,grid:saved.grid,rows:rows)
    RadioAnalysisCache.write(bad,to:file)
    let fresh = PassageIndex()
    #expect(try !fresh.load(song,cache:cache,cachedOnly:true))
    #expect(try fresh.load(song,cache:cache,cachedOnly:false))
    #expect(fresh.records[song.id]?.rows.first?.low == saved.rows.first?.low)
    let bins = try RegionAudio(PCMReader(song.url),start:0,end:1.08,tonal:true).bins
    #expect(bins.allSatisfy { $0.pitch == 9 && $0.notes & (1 << 9) != 0 })
  }

  @Test func draftRejectsUnrenderableSamplesAndEditsToInheritedFeedback() throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    let song = try f.tone("a",220), songs = ["a":song]
    let lead = PassageDraft.Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0,
      moves:[.init(beat:1,echo:0.2),.init(beat:4,feedback:0.8)])
    let score = try DeckPassage.resolve("live",.init(parts:[lead]),songs:songs)
    #expect(throws:PlayerIssue.self) {
      try LiveRevision.draft(score,beat:2,edits:[["part":1,"remove_move":4]],extra:[])
    }
    let cut = try RadioSample.read(song,name:"tone",stem:nil,start:2,seconds:1)
    let hit = SamplePattern.Hit(beat:0,duration_beats:5)
    let part = PassageDraft.Part(deck:5,id:"a",start:0,end:8,cue_seconds:2,
      sampler:.init(key:cut.cut.key,hits:[hit]))
    #expect(throws:PlayerIssue.self) {
      try DeckPassage.resolve("too long",.init(parts:[lead,part]),songs:songs,samples:[cut.cut.key:cut])
    }
    let many = SamplePattern(key:"cut",hits:(0..<7).map { .init(beat:Double($0),pitch:$0,keep_duration:true) })
    #expect(throws:PlayerIssue.self) { try many.stretches(sourceFrames:8*48000,beat:0.5) }
  }

  @Test func savedPairUsesAudioDurationAndValidatesEffects() throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    var a = try f.tone("a",220), b = try f.tone("b",330)
    a.duration = 0
    b.duration = 5
    let songs = ["a":a,"b":b]
    var mix = ScheduledMix(exit:5,overlap:.init(delay:0,entry:2,rate:1,seconds:4,matched:true,beats:8),bars:2)
    func saved() -> SavedHandover {
      SavedHandover(.init(from:"a",to:"b",analysed:true,mix:mix))
    }
    #expect(try saved().restore(songs).mix.exit == 5)
    mix.overlap.fx = [.init(channel:.outgoing,moves:[.init(at:0.2,echo:0.4)],feedback:1.3)]
    #expect(throws:PlayerIssue.self) { try saved().restore(songs) }
  }

  @Test func decoderReadsBothSidesOfPageBoundaries() throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    let song = try f.tone("a",220)
    let pages = try StereoPages(PCMReader(song.url))
    for position in [32767.5,65535.5,32766.5,65536.0,0] {
      let value = try pages.source(at:position)
      let expected = 0.2*sin(2*Double.pi*220*position/48000)
      #expect(abs(Double(value.x)-expected) < 0.0001)
    }
    #expect(throws:PlayerIssue.self) { try pages.loadPage(containing:pages.length) }
    #expect(throws:PlayerIssue.self) { try RecentMix().review(start:0,seconds:Int.max) }
  }
}
