import AVFoundation
import Testing
import RadioBackend
@testable import FourFourRadio

struct PerformanceToolsTests {
  let f = PassageTests()
  typealias Part = PassageDraft.Part
  var db: URL { f.root.appendingPathComponent("library.json") }
  func cleanup() { try? FileManager.default.removeItem(at:f.root) }

  @Test func pitchLengthAndVocalModeAreIndependent() throws {
    defer { cleanup() }
    let sample = try RadioSample.read(f.tone("note",220),name:"voice",stem:nil,start:1,seconds:1)
    func play(_ hit: SamplePattern.Hit) throws -> [Float] {
      let seq = try SampleSequence(sample,pattern:.init(key:sample.cut.key,hits:[hit]),start:0,end:4,beat:0.5)
      return (0..<96000).map { seq.sample($0).x }
    }
    let old = try play(.init(beat:0,pitch:12))
    #expect(f.level(old,at:0.1,hz:440) > 0.15)
    #expect(old[24000...].allSatisfy { $0 == 0 })
    for vocal in [false,true] {
      let held = try play(.init(beat:0,pitch:12,keep_duration:true,preserve_formants:vocal))
      #expect(f.level(held,at:0.72,hz:440) > 0.10)
      #expect(f.level(held,at:0.72,hz:220) < 0.02)
      #expect(held[48000...].allSatisfy { $0 == 0 })
    }
    let long = try play(.init(beat:0,reverse:true,duration_beats:3))
    #expect(f.level(long,at:1.1,hz:220) > 0.12)
    #expect(long[72000...].allSatisfy { $0 == 0 })
    #expect(throws:PlayerIssue.self) { try play(.init(beat:0,duration_beats:5)) }
    #expect(throws:PlayerIssue.self) { try play(.init(beat:0,duration_beats:2,keep_duration:true)) }
  }

  @Test func liveRevisionPreservesThePlayingDeckAndChangesOnlyFutureAudio() throws {
    defer { cleanup() }
    let songs = try f.library()
    let parts = [Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0),
                 Part(deck:2,id:"b",start:0,end:4,cue_seconds:1,loop_beats:2,
                      moves:[.init(beat:0,gain:0.8),.init(beat:4,gain:0.4)])]
    let base = try DeckPassage.resolve("base",.init(parts:parts),songs:songs)
    let edits: [Object] = [["part":2,"end":8,"move":["beat":4,"gain":0.65] as Object]]
    let draft = try LiveRevision.draft(base,beat:2,edits:edits,extra:[
      Part(deck:3,id:"c",start:3,end:7,cue_seconds:2,loop_beats:1)])
    let next = try DeckPassage.resolve("new",draft,songs:songs)
    let edit = try LiveRevision(base:base,next:next,beat:2)
    let player = try PassagePlayer(base), rack = PassageRack()
    let id = player.lead.playID
    rack.playing = player
    try rack.revise(edit,order:Array(songs.values))
    #expect(throws:PlayerIssue.self) { try rack.revise(edit,order:[]) }
    let buf = try PerformanceWindow.buffer(frames:96000)
    try player.render(buf)
    #expect(buf.frameLength == 48000)
    let reference = f.values(try PassagePlayer.excerpt(base,beat:0,seconds:2))
    #expect(f.values(buf) == Array(reference.prefix(48000)))
    let run = try #require(player.atRevision())
    #expect(run.lead.playID == id && run.frame == 48000)
    #expect(throws:PlayerIssue.self) { try rack.revise(edit,order:[]) }
    var x = [Float]()
    while run.frame < run.total {
      try run.render(buf)
      x += f.values(buf)
    }
    #expect(abs(x[0]-reference[48000]) < 0.00001)
    #expect(f.level(x,at:0.1,hz:1200) < 0.001)
    // 0.2 source, default layer fader 0.35, master scale 0.70.
    #expect(abs(f.level(x,at:1.6,hz:1200)-0.049) < 0.001)
    #expect(f.level(x,at:1.6,hz:700) > 0.06)
    #expect(throws:PlayerIssue.self) { try LiveRevision.draft(base,beat:2,edits:[["part":1,"move":["beat":1,"low":0]]],extra:[]) }
    #expect(throws:PlayerIssue.self) { try LiveRevision.draft(base,beat:2,edits:[],extra:[parts[1]]) }
  }

  @Test func moveFutureHandoffOrFadeOntoCurrentLead() throws {
    defer { cleanup() }
    let songs = try f.library()
    let base = try DeckPassage.resolve("pair",.init(parts:Array(f.parts.prefix(2))),songs:songs)
    let draft = try LiveRevision.draft(base,beat:1,edits:[["part":2,"lead_beat":5],
          ["part":1,"move":["beat":4,"low":0]],["part":2,"move":["beat":5,"low":1]]],extra:[])
    #expect(draft.parts[1].lead_beat == 5)
    #expect(draft.parts[0].moves?.last?.low == 0)
    let run = try PassagePlayer(base)
    #expect(throws:PlayerIssue.self) { try run.endOnLead("pair",beat:2,length:2) }
    try run.endOnLead("pair",beat:2,length:1)
    let pcm = try PerformanceWindow.buffer(frames:96000)
    var x = [Float]()
    while run.frame < 72000 {
      try run.render(pcm)
      x += f.values(pcm)
    }
    #expect(run.frame == 72000 && run.lead.song.id == "a")
    #expect(f.level(x,at:1.3,hz:100) > 0.11)
    #expect(f.level(x,at:1.3,hz:700) < f.level(x,at:0.85,hz:700)*0.45)
  }

  @Test func comparePresentedAudioAndEnforceClipPermission() async throws {
    defer { cleanup() }
    let a = try f.tone("a",330), library = Catalog([a],memoryURL:db)
    let studio = PassageStudio(), recent = studio.bank.recent
    let score = try DeckPassage.resolve("test",.init(parts:[Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0)]),songs:library.byID)
    let played = try PassagePlayer.excerpt(score,beat:0,seconds:2)
    var head = Playhead(song:a,bpm:120)
    recent.append(played,head:head,score:score)
    let (json,clip) = try await studio.performanceReview(["seconds":2,"passage":"test"],library:library,allowance:0,takes:[:])
    let result = try #require(JSONSerialization.jsonObject(with:Data(json.utf8)) as? Object)
    #expect(result["difference_rms_dbfs"] as? Double == -100 && clip == nil)
    let aligned = try await studio.performanceReview(["seconds":1,"passage":"test","beat":1],library:library,allowance:0,takes:[:]).0
    let detail = try #require(JSONSerialization.jsonObject(with:Data(aligned.utf8)) as? Object)
    #expect(detail["start_seconds"] as? Double == 0.5 && detail["difference_rms_dbfs"] as? Double == -100)
    #expect(throws:PlayerIssue.self) { try recent.presentedStart("test",beat:3,seconds:1) }
    await #expect(throws:PlayerIssue.self) {
      try await studio.performanceReview(["seconds":1,"listen":true],library:library,allowance:0,takes:[:])
    }
    let audio = try await studio.performanceReview(["seconds":1,"listen":true],library:library,allowance:1,takes:[:]).1
    #expect(audio?.seconds == 1 && audio?.trackIDs == ["a"])
    head.song?.mixIntent.protected = [0..<3]
    recent.append(played,head:head,score:score)
    #expect(throws:PlayerIssue.self) { try recent.review(start:nil,seconds:1) }
    #expect(throws:PlayerIssue.self) { try recent.review(start:5,seconds:1) }
  }

  @Test func realRecorderAndTimelineUseTheSameAcceptedBlocks() throws {
    defer { cleanup() }
    let a = try f.tone("a",440), b = try f.tone("b",550)
    let log = PerformanceLog(), writer = RadioMixRecorder()
    let url = f.root.appendingPathComponent("live.wav")
    let buffer = try RecentMixTests().tone(0.1)
    log.begin(url,library:db,root:f.root)
    try writer.start(at:url,rate:48000,onFirstWrite:{},onError:{ _ in Issue.record("Recording failed") })
    for song in [a,a,b,b,b,b] {
      let head = Playhead(song:song,bpm:120)
      writer.append(buffer) { log.append(head,frames:24000,passage:nil,audio:buffer) }
    }
    writer.finishBeforeQuit()
    log.finish(success:true,wait:true)
    let listed = try #require(PerformanceLog.list(db,offset:0).first)
    let id = try #require(listed["recording"] as? String)
    #expect(listed["tracks"] as? Int == 2)
    let summary = db.appendingPathExtension("performances").appendingPathComponent(id+".plist.summary")
    try Data().write(to:summary)
    #expect(PerformanceLog.list(db,offset:0).first?["tracks"] as? Int == 2)
    #expect(try Data(contentsOf:summary).count > 0)
    let page = try PerformanceLog.timeline(id,library:db,offset:0)
    let changes = try #require(page["changes"] as? [Object])
    #expect(changes.count == 2 && changes.last?["at_seconds"] as? Double == 1)
    let window = try PerformanceLog.read(id,library:db,start:1,seconds:1,root:f.root)
    #expect(window.pcm.frameLength == 48000 && window.ids.contains("b"))
    #expect(abs(f.values(window.pcm)[2000]-0.1) < 0.002)
    #expect(throws:PlayerIssue.self) { try PerformanceLog.read(id,library:nil,start:1,seconds:1,root:f.root) }
    let renamed = f.root.appendingPathComponent("Session.wav")
    try FileManager.default.moveItem(at:url,to:renamed)
    let entry = try #require(PerformanceLog.entries(db,root:f.root).first)
    #expect(entry.title == "Session" && entry.available && entry.tracks == 2 && entry.seconds == 3)
    let timeline = try #require(PerformanceLog.load(entry.id,library:db))
    #expect(timeline.studio == nil && timeline.studioError == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath:f.root.path).allSatisfy { !$0.hasSuffix(".djset") })
    #expect(timeline.trackChanges.map(\.time) == [0,1])
    let recovered = try PerformanceLog.read(id,library:db,start:1,seconds:1,root:f.root)
    #expect(f.values(recovered.pcm) == f.values(window.pcm))
    try Data().write(to:url)
    #expect(PerformanceLog.entries(db,root:f.root).first?.available == false)
    #expect(throws:PlayerIssue.self) { try PerformanceLog.read(id,library:db,start:1,seconds:1,root:f.root) }
  }
}

extension PerformanceToolsTests {
  @Test func persistDraftGrooveMasterAndPairAcrossSessions() async throws {
    defer { cleanup() }
    let a = try f.tone("a",230), b = try f.tone("b",330)
    let library = Catalog([a,b],memoryURL:db)
    let first = PassageStudio(), second = PassageStudio()
    let lead = Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0,
                    moves:[.init(beat:3,low:0.1,echo:0.5),.init(beat:7,low:1,echo:0)])
    let layer = Part(deck:2,id:"b",start:0,end:6,cue_seconds:2,loop_beats:2)
    let score = try DeckPassage.resolve("score",.init(parts:[lead,layer]),songs:library.byID)
    let audio = try PassagePlayer.excerpt(score,beat:0,seconds:2)
    first.bank.recent.append(audio,head:Playhead(song:a,bpm:120,passage:true,sourceIDs:["a","b","a"]),score:score)
    let sample = try first.bank.recent.capture("mix",at:0,beats:2)
    first.bank.storeMaster(sample)
    let mix = ScheduledMix(exit:5,overlap:.init(delay:0,entry:2,rate:1,seconds:4,matched:true,
                           bassOut:0.4,bassIn:0.85,beats:8),bars:2)
    let take = TransitionTake(from:"a",to:"b",analysed:true,mix:mix)
    func save(_ options: Object) async throws -> String {
      let args = options.merging(["action":"save","name":"test notes"]) { a,_ in a }
      let row = try await first.repertoire(args,library:library,active:[:],takes:["pair":take],nextID:"unused").0
      return try #require(row["item"] as? String)
    }
    func recall(_ id: String) async throws -> (Object,TransitionTake?) {
      try await second.repertoire(["action":"recall","item":id],library:library,active:[:],takes:[:],nextID:"fresh")
    }
    let p = try await save(["passage":"score","adapt":"slow down"])
    let m = try await save(["key":sample.cut.key,"bpm":120.0])
    let h = try await save(["audition_id":"pair"])
    _ = try await second.repertoire(["action":"annotate","item":p,"feedback":"Excellent percussion"],
          library:library,active:[:],takes:[:],nextID:"")
    let storage = try Repertoire(library)
    #expect(try storage.search("percussion slow",offset:0)["count"] as? Int == 1)
    #expect(try storage.search("",offset:0)["count"] as? Int == 3)
    let other = try Repertoire(Catalog([a,b],memoryURL:f.root.appendingPathComponent("other")))
    #expect(throws:PlayerIssue.self) { try other.read(p) }
    _ = try await recall(p)
    let restored = try #require(second.drafts.values.first)
    #expect(restored.draft.parts == [lead,layer])
    #expect(try f.values(PassagePlayer.excerpt(restored,beat:0,seconds:2)) == f.values(audio))
    let sampleRow = try await recall(m).0
    #expect(sampleRow["hits"] != nil)
    #expect(Set((sampleRow["tracks"] as? [String:String] ?? [:]).keys) == ["a","b"])
    #expect(second.bank.masterCuts.first?.frames == sample.frames)
    let (pair,t) = try await recall(h)
    #expect(pair["audition_id"] as? String == "fresh")
    #expect(t?.mix.overlap.bassIn == 0.85 && t?.mix.exit == 5 && t?.mix.bars == 2)
    try Data().write(to:b.url)
    await #expect(throws:PlayerIssue.self) { try await recall(p) }
    await #expect(throws:PlayerIssue.self) { try await recall(h) }
    await #expect(throws:PlayerIssue.self) { try await recall(m) }
  }

  // Plain tones and short noise-free pulses make the expected local matches deterministic.
  func testRecord(_ name: String, pulsed: Bool) throws -> Song {
    let song = try f.tone(name,440)
    let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:48000))
    pcm.frameLength = 48000
    let raw = try #require(pcm.floatChannelData)
    let dest = try AVAudioFile(forWriting:song.url,settings:fmt.settings)
    let notes = [440.0,523.251,659.255]
    var base = [Float](repeating:0,count:48000)
    for i in 0..<48000 {
      let t = Double(i)/48000
      for hz in notes { base[i] += Float(0.08*sin(t*2*Double.pi*hz)) }
      if pulsed && i%24000 > 3500 { base[i] = 0 }
    }
    for sec in 0..<12 {
      for i in 0..<48000 {
        raw[0][i] = base[i] * (sec < 4 ? 0.22 : 1)
        raw[1][i] = raw[0][i]
      }
      try dest.write(from:pcm)
    }
    return song
  }

  @Test func musicalSearchUsesEstimatedEvidenceAndInvalidatesChangedFiles() throws {
    defer { cleanup() }
    let a = try testRecord("keys",pulsed:false), b = try testRecord("tops",pulsed:true)
    let catalog = Catalog([a,b],memoryURL:db)
    let cache = f.root.appendingPathComponent("scan")
    let index = catalog.passageIndex
    func find(_ args: Object) throws -> [String] {
      let row = try index.search(args,in:catalog)
      return (row["rows"] as? [Object] ?? []).compactMap { $0["id"] as? String }
    }
    #expect(try find(["kind":"any"]).isEmpty)
    for song in [a,b] {
      #expect(try index.load(song,cache:cache,cachedOnly:false))
    }
    #expect(try find(["kind":"sustained","chord":"minor","bars":2]) == ["keys"])
    #expect(try find(["kind":"sustained","chord":"major"]).isEmpty)
    #expect(try find(["kind":"percussion"]) == ["tops"])
    #expect(try find(["kind":"build"]).contains("keys"))
    #expect(try find(["kind":"rhythm","reference_id":"tops","reference_seconds":4]).first == "tops")
    #expect(try find(["kind":"any","voice":"absent"]).isEmpty)
    #expect(try find(["kind":"isolated_vocal"]).isEmpty)
    #expect(try find(["kind":"any","min_bpm":121]).isEmpty)
    #expect(try find(["kind":"any","offset":1,"limit":1]).count == 1)
    #expect(throws:PlayerIssue.self) { try find(["kind":"any","bars":5]) }
    let director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"test",web:false)
    let session = try LibraryExploration.Session(catalog,director:director,options:.init())
    let row = try session.perform("find_passages",["kind":"percussion"])
    #expect(row["total_matches"] as? Int == 1)
    #expect(try session.perform("inspect_region",["id":"tops","bars":1])["error"] == nil)
    let next = PassageIndex()
    #expect(try next.load(a,cache:cache,cachedOnly:true))
    var changed = a
    changed.bpm = 122
    #expect(try !next.load(changed,cache:cache,cachedOnly:true))
    try Data().write(to:b.url)
    #expect(try !next.load(b,cache:cache,cachedOnly:true))
    #expect(next.count == 0)
  }

  @Test @MainActor func scanPauseIsPersistent() {
    let name = "passages-"+UUID().uuidString
    let d = UserDefaults(suiteName:name)!
    defer { d.removePersistentDomain(forName:name) }
    let scan = PassageScan(d)
    #expect(scan.enabled)
    scan.enabled = false
    #expect(!PassageScan(d).enabled)
  }
}

extension PerformanceToolsTests {
  @Test @MainActor func liveToolRevisesOutputAndReleasesWithoutLosingTheQueue() async throws {
    defer { cleanup() }
    let a = try f.tone("a",220,bpm:122), b = try f.tone("b",440,bpm:122), c = try f.tone("c",720,bpm:122)
    let library = Catalog([a,b,c],memoryURL:db)
    let parts = [Part(deck:1,id:"a",start:0,end:34,cue_seconds:1,lead_beat:0),
                 Part(deck:2,id:"b",start:28,end:36,cue_seconds:2,lead_beat:32),
                 Part(deck:3,id:"c",start:0,end:12,cue_seconds:2,loop_beats:2)]
    let score = try DeckPassage.resolve("base",.init(parts:parts),songs:library.byID)
    let fixture = RouteFixture([RouteFixture.local]), studio = PassageStudio()
    let output = fixture.output()
    defer { output.setPlaying(false) }
    var receipts = [String](), state = OutputState()
    output.onChange = { state = $0 }
    output.onPerformance = { receipts.append($0) }
    output.setMixPoints(true)
    output.enqueue([a,b],replace:true,start:false,passages:[try PassagePlayer(score)])
    try await f.waitFor { state.head.playID != nil && receipts.contains { $0.hasPrefix("Scheduled") } }
    let origin = state.head.playID
    let turn = DJTurn(messages:[],playing:true,deckControl:{ request in
      await output.performance(request,seek:nil,origin:origin)
    })
    for provider in [Provider.openAI,.anthropic] {
      let model = Director(provider:provider,model:"fixture",key:"fake",web:false)
      let tools = model.tools(allowed:nil,includeWeb:false,hasMemory:true,mixPoints:true,dj:turn)
      let schema = try Director.json(tools)
      for tool in ["revise_passage","find_passages","review_performance","repertoire","preserve_formants"] {
        #expect(schema.contains(tool))
      }
    }
    output.setPlaying(true)
    try await f.waitFor { receipts.contains { $0.hasPrefix("Started base") } }
    func edit(_ args: Object) async throws -> String {
      try await studio.perform("revise_passage",args:args,dj:turn,library:library,active:library.byID,allowance:0,known:{ _ in true }).0
    }
    let armed = try await edit(["passage":"base","at_beat":12,
                               "edits":[["part":3,"end":24],["part":2,"end":38]]])
    try #require(armed.hasPrefix("Armed revision"),"\(armed)")
    let stale = try await edit(["passage":"base","at_beat":2,"exit_beats":1])
    #expect(stale.hasPrefix("Rejected"))
    try await f.waitFor { receipts.contains { $0.hasPrefix("Applied revision") } }
    let status = await output.performance(.status,seek:nil,origin:origin)
    let data = try #require(JSONSerialization.jsonObject(with:Data(status.utf8)) as? Object)
    let id = try #require((data["rendering"] as? Object)?["passage"] as? String)
    let exit = try await edit(["passage":id,"at_beat":21,"exit_beats":2])
    try #require(exit.hasPrefix("Armed return"),"\(exit)")
    try await f.waitFor { receipts.contains { $0.hasPrefix("Returned to lead") } }
    #expect(state.head.song?.id == "a" && state.upcoming.first?.id == "b")
  }
}

extension PerformanceToolsTests {
  @Test func extendLoopAndLeadOnFinalBeatPreservesEveryFrameAndEffectTail() throws {
    defer { cleanup() }
    let a = try f.tone("a",220), b = try f.tone("b",550)
    let songs = ["a":a,"b":b]
    let parts = [Part(deck:1,id:"a",start:0,end:4,cue_seconds:1,lead_beat:0),
                 Part(deck:2,id:"b",start:0,end:4,cue_seconds:1,loop_beats:2,
                      moves:[.init(beat:0,gain:0.7,echo:0.6),.init(beat:3,filter:0.25)])]
    let base = try DeckPassage.resolve("short",.init(parts:parts),songs:songs)
    let draft = try LiveRevision.draft(base,beat:4,edits:[["part":1,"end":8],["part":2,"end":8]],extra:[])
    let score = try DeckPassage.resolve("extended",draft,songs:songs,maintaining:base)
    let edit = try LiveRevision(base:base,next:score,beat:4)
    let rack = PassageRack(), run = try PassagePlayer(base)
    rack.playing = run
    try rack.revise(edit,order:[a])
    let buf = try PerformanceWindow.buffer(frames:96000)
    try run.render(buf)
    var played = f.values(buf)
    let continuation = try #require(run.atRevision())
    try continuation.render(buf)
    played += f.values(buf)
    let full = f.values(try PassagePlayer.excerpt(score,beat:0,seconds:4))
    #expect(played.count == full.count)
    #expect(zip(played,full).allSatisfy { abs($0-$1) < 0.00001 })
    let late = try PassagePlayer(base)
    try late.render(buf,limit:95000)
    rack.playing = late
    let tooLate = try LiveRevision(base:base,next:score,beat:4)
    #expect(throws:PlayerIssue.self) { try rack.revise(tooLate,order:[a]) }
    #expect(late.revision == nil)
  }
}
