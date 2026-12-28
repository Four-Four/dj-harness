import AVFoundation
import Testing
@testable import FourFourRadio

struct CreativeToolsTests {
  let f = PassageTests()
  typealias Part = PassageDraft.Part

  // One source and four independent, sample-aligned signals. A transient
  // every half second, a voice on seconds 2–4 and a bass cut at second 4.
  func fixture() throws -> (Song,[String:URL]) {
    let song = try f.tone("a",440)
    let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    var files = [String:URL]()
    for stem in StemLane.allCases { files[stem.rawValue] = f.root.appendingPathComponent(stem.rawValue + ".caf") }
    let outputs = try ([song.url]+StemLane.allCases.map { files[$0.rawValue]! }).map {
      try AVAudioFile(forWriting:$0,settings:fmt.settings)
    }
    let buf = try #require(AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:48000))
    buf.frameLength = 48000
    let x = try #require(buf.floatChannelData)
    let phase = 2 * Double.pi/48000
    var waves = [[Float]]()
    for hz in [70.0,110,440,660] {
      waves.append((0..<48000).map { Float(sin(phase*hz*Double($0))) })
    }
    for second in 0..<22 {
      for i in 0..<5 {
        for n in 0..<48000 {
          let d: Float = n%24000 < 3840 ? 0.34*waves[0][n] : 0
          let b: Float = second < 4 ? 0.14*waves[1][n] : 0
          let v: Float = (2..<4).contains(second) ? 0.22*waves[2][n] : 0
          let m: Float = 0.05*waves[3][n]
          let y: Float
          switch i {
          case 1: y = d
          case 2: y = b
          case 3: y = v
          case 4: y = m
          default: y = d+b+v+m
          }
          x[0][n] = y
          x[1][n] = y*0.85
        }
        try outputs[i].write(from:buf)
      }
    }
    return (song,files)
  }

  @Test func mapUsesMeasuredBarsAndDistinguishesUnknownFromQuiet() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let (a,paths) = try fixture()
    let map = try RegionMap.inspect(a,args:["bars":8]) { _ in paths }
    let rows = try #require(map["windows"] as? [Object])
    try #require(rows.count == 8)
    #expect(map["next_start_bar"] as? Int == 9)
    #expect(map["vocal_spans_seconds"] as? [[Double]] == [[2,4]])
    #expect(rows[1]["dominant_pitch_class"] as? String == "A")
    #expect(rows[0]["vocal_seconds"] as? Double == 0 && rows[1]["vocal_seconds"] as? Double == 2)
    #expect(rows[2]["bass_stem_dbfs"] as? Double == -100)
    let loops = try #require(map["loop_candidates"] as? [Object])
    #expect(loops.count == 1 && loops.first?["cue_seconds"] as? Double == 8)
    let page = try RegionMap.inspect(a,args:["start_seconds":5.3,"bars":4,"group_bars":2]) { _ in [:] }
    #expect(page["start_seconds"] as? Double == 4)
    #expect(page["voice_source"] as? String == "unknown" && page["vocal_spans_seconds"] == nil)
    #expect((page["windows"] as? [Object])?.count == 2)
    #expect(try !Director.json(map).contains(f.root.path))
    for args: Object in [["start_bar":0],["bars":65],["group_bars":3],["start_bar":2,"start_seconds":4],["start_bar":90]] {
      #expect(throws:PlayerIssue.self) { try RegionMap.inspect(a,args:args) }
    }
  }

  @Test func dryIdentityMuteAndVocalDelayOnALead() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let (a,paths) = try fixture()
    func render(_ moves: [StemMove]?) throws -> [Float] {
      let p = Part(deck:1,id:"a",start:0,end:12,cue_seconds:0,lead_beat:0,stem_moves:moves,echo_beats:1)
      let plan = try DeckPassage.resolve("s",.init(parts:[p]),songs:["a":a],stems:{ _ in paths })
      return f.values(try PassagePlayer.excerpt(plan,beat:4,seconds:3))
    }
    let original = try render(nil)
    let unity = try render([.init(stem:.vocals,beat:0,gain:1)])
    let unchanged = original == unity
    #expect(unchanged)
    let off = StemLane.allCases.map { StemMove(stem:$0,beat:0,gain:0) }
    let silent = try render(off).allSatisfy { $0 == 0 }
    #expect(silent)
    let dub = try render([.init(stem:.bass,beat:0,gain:0),.init(stem:.vocals,beat:0,echo:1)])
    #expect(f.level(dub,at:0.22,hz:110) < 0.001)
    #expect(f.level(dub,at:0.22,hz:440) > 0.15)
    #expect(f.level(dub,at:2.2,hz:440) > 0.01)
    #expect(abs(f.level(dub,at:2.2,hz:660)-f.level(original,at:2.2,hz:660)) < 0.001)
  }

  @Test func stretchedStemUsesOriginalGrainsAndLoopSeam() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",120), b = try f.tone("b",633,bpm:124)
    let paths = Dictionary(uniqueKeysWithValues:StemLane.allCases.map { ($0.rawValue,b.url) })
    for cycle: Int? in [nil,2] {
      func audio(_ isolate: Bool) throws -> [Float] {
        let mute = StemLane.allCases.filter { $0 != .instruments }.map { StemMove(stem:$0,beat:0,gain:0) }
        let lead = Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0)
        let layer = Part(deck:2,id:"b",start:0,end:8,cue_seconds:2,loop_beats:cycle,stem_moves:isolate ? mute : nil)
        let plan = try DeckPassage.resolve("x",.init(parts:[lead,layer]),songs:["a":a,"b":b],stems:{ _ in paths })
        #expect(plan.clips[1].rate < 0.99)
        return f.values(try PassagePlayer.excerpt(plan,beat:0,seconds:3))
      }
      let normal = try audio(false), isolated = try audio(true)
      let error = zip(normal,isolated).reduce(Float.zero) { max($0,abs($1.0-$1.1)) }
      #expect(error < 0.00001)
      #expect(f.level(isolated,at:1.2,hz:633) > 0.02)
    }
  }

  @Test func validatesStemMovesAndKeepsDraftIntact() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",180)
    let mute = StemMove(stem:.drums,beat:0,gain:0)
    let lead = Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0,stem_moves:[mute])
    let base = PassageDraft(parts:[lead])
    #expect(throws:PlayerIssue.self) { try DeckPassage.resolve("s",base,songs:["a":a],stems:{ _ in [:] }) }
    let copy = try base.edited([["part":1,"stem_moves":[] as [Object]]])
    #expect(copy.parts[0].stem_moves == nil && base.parts[0].stem_moves == [mute])
    let cleared = try DeckPassage.resolve("plain",copy,songs:["a":a],stems:{ _ in [:] })
    #expect(cleared.first.stemFiles == nil)
    let saved = try JSONDecoder().decode(PassageDraft.self,from:JSONEncoder().encode(base))
    #expect(saved.parts == base.parts)
    for moves: [StemMove] in [[mute,mute],[.init(stem:.bass,beat:1,gain:2)],
                             [.init(stem:.drums,beat:9,echo:1)],[.init(stem:.vocals,beat:2)]] {
      var p = lead
      p.stem_moves = moves
      #expect(throws:PlayerIssue.self) { try StemMove.validate(p) }
    }
    var solo = lead
    solo.stem = "drums"
    #expect(throws:PlayerIssue.self) { try StemMove.validate(solo) }
  }

  @Test func localComparisonPreservesBaseReportsPerTakeErrorsAndMeasuresActualOutput() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",70), b = try f.tone("b",95)
    let library = Catalog([a,b],memoryURL:f.root.appendingPathComponent("memory.sqlite"))
    let studio = PassageStudio()
    let parts = [Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0),
                 Part(deck:2,id:"b",start:0,end:8,cue_seconds:1,lead_beat:4)]
    studio.drafts["base"] = try DeckPassage.resolve("base",.init(parts:parts),songs:library.byID)
    let variants: [Object] = [["passage":"base","beat":2],
      ["passage":"base","beat":2,"edits":[["part":2,"move":["beat":0,"gain":0]] as Object]],
      ["passage":"absent","beat":0]]
    let result = try await TransitionComparison.run(["seconds":1,"variants":variants],studio:studio,
      library:library,active:[:],current:nil,playback:Playhead(),next:nil,firstID:1,known:{ _ in true })
    let rows = result.rows
    try #require(rows.count == 3)
    #expect(rows[0]["bass_overlap_seconds"] as? Double == 1)
    #expect(rows[1]["bass_overlap_seconds"] as? Double == 0)
    #expect(rows[0]["vocal_unknown_channels"] as? [Int] == [1,2])
    #expect(rows[0]["estimated_vocal_overlap_seconds"] == nil)
    #expect(rows[2]["error"] != nil && rows[2]["passage"] == nil)
    #expect(studio.drafts["base"]?.draft.parts == parts && studio.drafts.count == 2)
    #expect(result.response["audio_sent"] as? Bool == false)
    let text = try Director.json(result.response)
    #expect(!text.contains("audio_url") && !text.contains(f.root.path))
  }

  @Test @MainActor func chooseLocalVersionWithoutUploadingClips() async throws {
    try await chooseVersion(listen:false)
  }

  @Test @MainActor func compareWithAudioOnlyOnTheNextRequest() async throws {
    try await chooseVersion(listen:true)
  }

  @MainActor private func chooseVersion(listen:Bool) async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",70), b = try f.tone("b",95)
    let library = Catalog([a,b],memoryURL:f.root.appendingPathComponent("memory.sqlite"))
    let turn = DJTurn(messages:[],playing:true,canSchedule:true)
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"test",web:false)
    var requests = 0
    director.transport = { request in
      requests += 1
      let data = try #require(request.httpBody)
      let body = try #require(try JSONSerialization.jsonObject(with:data) as? Object)
      let tools = try #require(body["tools"] as? [Object])
      let names = tools.compactMap { $0["name"] as? String }
      let input = try #require(body["input"] as? [Object])
      let prompt = try AstraPayload.developer(body)
      #expect(prompt.contains("compare_transitions") && prompt.contains("stem_moves") && prompt.contains("inspect_region"))
      let clips = input.flatMap { $0["content"] as? [Object] ?? [] }.compactMap { $0["audio_url"] as? String }
      let count = listen && requests == 2 ? 2 : 0
      #expect(clips.count == count)
      func call(_ name: String, _ args: Object) throws -> Object {
        ["type":"function_call","name":name,"arguments":try Director.json(args),"call_id":UUID().uuidString]
      }
      let response: [Object]
      if requests == 1 {
        #expect(names.contains("compare_transitions") && names.contains("inspect_region"))
        #expect(names.contains("audition_transition") == listen)
        #expect(names.contains("rehearse_passage") == listen)
        let variants: [Object] = [[:],["bass_in":0.85]]
        response = try [call("inspect_region",["id":"a","bars":1]),
                        call("compare_transitions",["from":"a","to":"b","seconds":1,"variants":variants,
                                                   "listen":listen] as Object)]
      } else {
        let answers = input.compactMap { $0["output"] as? String }.joined()
        #expect(answers.contains("mix-2") && answers.contains("low_dbfs") && answers.contains("bass_overlap_seconds"))
        if listen && requests == 2 {
          #expect(answers.contains("preview_gain_db") && answers.contains("\"seconds_left\":10"))
          response = try [call("inspect_region",["id":"b","bars":1])]
        } else {
          guard requests == (listen ? 3 : 2) else { throw PlayerIssue("Unexpected request.") }
          response = try [call("reply",["use_auditions":["mix-2"]])]
        }
      }
      let result = try JSONSerialization.data(withJSONObject:["output":response,"usage":["input_tokens":320,"output_tokens":50]] as Object)
      return (result,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    var head = Playhead()
    head.song = a
    head.schedule = ScheduledMix(exit:5,overlap:.init(delay:0,entry:1,rate:1,seconds:4,matched:true,bassOut:0.35,bassIn:0.75,beats:8))
    let pick = try await director.select(catalog:library,instructions:[],notes:"",history:[],current:a,
      excluded:["a"],playback:head,queued:[b],clipSeconds:listen ? 12 : 0,mixPoints:true,dj:turn)
    let expectedRequests = listen ? 3 : 2
    #expect(requests == expectedRequests)
    #expect(pick.auditions.first?.mix.overlap.bassIn == 0.85)
    #expect(head.schedule?.overlap.bassIn == 0.75)
    let other = Director(provider:.anthropic,model:"test",key:"test",web:false)
    let tools = other.tools(allowed:nil,includeWeb:false,hasMemory:true,mixPoints:true,dj:turn)
    let schema = try Director.json(tools)
    #expect(schema.contains("compare_transitions") && schema.contains("inspect_region") && schema.contains("stem_moves"))
    #expect(!schema.contains("audition_transition") && !schema.contains("rehearse_passage"))
  }

  @Test func bassMeterRejectsLoudMidrangeWithoutInventingTimingForAnUnmatchedPair() throws {
    let mix = ScheduledMix(exit:1,overlap:.init(delay:0,entry:0,rate:1,seconds:3,matched:false))
    let meter = try #require(AuditionMeter(offset:0,seconds:2,plan:mix,compare:true))
    for frame in 0..<96000 {
      let t = Double(frame)/48000
      let a = Float(0.18*sin(2*Double.pi*80*t))
      let b = Float(0.5*sin(2*Double.pi*(frame < 48000 ? 660 : 90)*t))
      meter.channel(.init(a,a),1,at:frame)
      meter.channel(.init(b,-b),2,at:frame)
    }
    let report = try #require(meter.comparison?.report)
    #expect(report["bass_overlap_seconds"] as? Double == 1)
    #expect(report["first_bass_overlap_seconds"] as? Double == 1)
    #expect(meter.attacks == nil)
    #expect(try meter.report() == nil)
  }

  @Test func movesAreReflectedInHandoffChecksAndMisalignedAudioIsRejected() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",70), b = try f.tone("b",95)
    let lead = Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0,
                    stem_moves:[.init(stem:.drums,beat:0,gain:1),.init(stem:.drums,beat:4,gain:0)])
    let second = Part(deck:2,id:"b",start:0,end:8,cue_seconds:1,lead_beat:4)
    let draft = PassageDraft(parts:[lead,second])
    let paths = Dictionary(uniqueKeysWithValues:StemLane.allCases.map { ($0.rawValue,a.url) })
    let score = try DeckPassage.resolve("switch",draft,songs:["a":a,"b":b],stems:{ _ in paths })
    #expect(score.handoffChecks.isEmpty)
    var gain = DeckStems.automation(lead,stem:.drums,frames:24000)
    #expect(gain.value(at:48000).bands.w == 0.5)
    let shortURL = f.root.appendingPathComponent("short.caf")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let buf = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4800))
    buf.frameLength = 4800
    try AVAudioFile(forWriting:shortURL,settings:format.settings).write(from:buf)
    var bad = paths
    bad["drums"] = shortURL
    #expect(throws:PlayerIssue.self) {
      let invalid = try DeckPassage.resolve("invalid",draft,songs:["a":a,"b":b],stems:{ _ in bad })
      _ = try PassagePlayer(invalid)
    }
  }

  @Test func fourDeckStemAutomationFeedsSharedReturnsAndDisplay() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let (a,paths) = try fixture()
    let lanes = StemLane.allCases.enumerated().map { i,stem in
      StemMove(stem:stem,beat:0,gain:Float(i+1)*0.2,echo:0.1,reverb:0.2)
    }
    let parts = (1...4).map { ch in
      Part(deck:ch,id:"a",start:0,end:6,cue_seconds:Double(ch-1),lead_beat:ch == 1 ? 0 : nil,
           stem_moves:lanes + [.init(stem:.drums,beat:4,gain:1)],shared:true)
    }
    let score = try DeckPassage.resolve("all",.init(parts:parts),songs:["a":a],stems:{ _ in paths })
    let live = try PassagePlayer(score)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let block = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:2048))
    var wet: Float = 0, last: Float = 0
    let started = Date()
    while live.frame < live.total {
      let start = live.frame
      try live.render(block)
      let view = live.monitor(from:start,leader:0)
      let levels = try #require(view.channels.last?.stemLevels)
      if start == 0 {
        #expect(view.count == 4 && view.lead == 1)
        #expect(view.channels.allSatisfy { $0.stemLevels?.label == "D20ER  B40ER  V60ER  I80ER" })
      }
      wet = max(wet,view.busPeak)
      last = levels.gains.x
      try #require(live.frame > start)
    }
    let elapsed = Date().timeIntervalSince(started)
    print("Four decks, 16 stem lanes, shared delay and room. Rendered 3 s in \(elapsed) s.")
    #expect(last == 1 && wet > 0.001 && live.frame == 144000)
  }

  @Test func explorationCanMapASuppliedRecordingAndRecoverFromAnInvalidRegion() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let song = try f.tone("a",230)
    let library = Catalog([song],memoryURL:f.root.appendingPathComponent("memory.sqlite"))
    let director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"test",web:false)
    let request = director.explorationRequest(.init(),turns:[],webEnabled:false)
    let tools = try #require(request["tools"] as? [Object])
    let names = tools.compactMap { $0["name"] as? String }
    #expect(names.filter { $0 == "inspect_region" }.count == 1 && !names.contains("listen"))
    let session = try LibraryExploration.Session(library,director:director,options:.init())
    let denied = try session.perform("inspect_region",["id":"a"])
    #expect(denied["error"] != nil)
    _ = try session.perform("list_tracks",[:])
    let invalid = try session.perform("inspect_region",["id":"a","bars":-1])
    #expect(invalid["error"] != nil)
    let map = try session.perform("inspect_region",["id":"a","bars":1])
    #expect(map["end_seconds"] as? Double == 2 && session.activity.seconds == 0)
  }

  @Test func measuredVoiceOverlapRespectsTheVocalFader() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let (a,paths) = try fixture()
    let lead = Part(deck:1,id:"a",start:0,end:10,cue_seconds:0,lead_beat:0,
                    stem_moves:[.init(stem:.bass,beat:0,gain:0.7)])
    for mute in [false,true] {
      let second = Part(deck:2,id:"a",start:0,end:10,cue_seconds:0,
                        stem_moves:[.init(stem:.vocals,beat:0,gain:mute ? 0 : 1)])
      let score = try DeckPassage.resolve("x",.init(parts:[lead,second]),songs:["a":a],stems:{ _ in paths })
      let row = try await TransitionComparison.inspect(score,beat:4,seconds:1)
      #expect(row["estimated_vocal_overlap_seconds"] as? Double == (mute ? 0 : 1))
    }
  }
}
