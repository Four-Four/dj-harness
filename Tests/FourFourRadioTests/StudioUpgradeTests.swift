// SPDX-License-Identifier: MIT
import Testing
import RadioBackend
import AVFoundation
@testable import FourFourRadio

struct StudioUpgradeTests {
  private let f = PassageTests()
  private var db: URL { f.root.appendingPathComponent("memory.sqlite") }
  private func cleanup() { try? FileManager.default.removeItem(at:f.root) }

  @Test @MainActor func studioCaptureRequiresOptInAndRemembersExplicitChoices() throws {
    let domain = "studio-capture-" + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName:domain))
    defer { prefs.removePersistentDomain(forName:domain) }
    func makeRecorder() -> StationRecording {
      StationRecording(RadioMixRecorder(),preferences:prefs)
    }
    let first = makeRecorder()
    #expect(!first.multitrack)
    #expect(prefs.object(forKey:"saveStudioChannels") == nil)
    first.multitrack = true
    let reopened = makeRecorder()
    #expect(reopened.multitrack)
    reopened.multitrack = false
    #expect(!makeRecorder().multitrack)
  }

  @Test @MainActor func timeOnlyExtendsAfterLocalPermission() async throws {
    defer { cleanup() }
    let clock = OpeningClock(seconds:1)
    let song = try f.tone("a",220)
    var expirations = 0
    clock.begin { expirations += 1 }
    clock.answer(true)
    #expect(clock.remaining == 1 && !clock.extended)
    _ = await clock.reserve(song,reason:"A longer layered opening")
    #expect(clock.question != nil && clock.candidate?.song.id == "a")
    clock.answer(true)
    #expect(clock.remaining == 2 && clock.question == nil)
    clock.answer(false)
    try await Task.sleep(for:.milliseconds(1150))
    #expect(expirations == 0)
    clock.finish()
    #expect(clock.candidate == nil)
    clock.begin { expirations += 1 }
    _ = await clock.reserve(song,reason:"Another set")
    #expect(!clock.extended && clock.question != nil)
    try await Task.sleep(for:.milliseconds(1150))
    #expect(expirations == 1 && clock.question == nil && !clock.waiting)
    #expect(OpeningClock.requestsMusic("Play me a house set"))
    #expect(!OpeningClock.requestsMusic("Rehearse, don't play"))
    #expect(!OpeningClock.requestsMusic("Review yesterday’s set"))
  }

  @Test @MainActor func toolsAcrossProviders() throws {
    let turn = DJTurn(messages:[],playing:false,startOpening:{ _,_ in Playhead() },openingClock:OpeningClock())
    for provider in [Provider.openAI,.anthropic] {
      let director = Director(provider:provider,model:"fixture",key:"offline",web:false)
      let schema = try Director.json(director.tools(allowed:nil,includeWeb:false,hasMemory:true,mixPoints:true,dj:turn))
      for k in ["reserve_opening","set_studio","evidence_id","if_stems_missing","kick_conflict","vocal_overlap","bar_offset"] {
        #expect(schema.contains(k))
      }
      let background = try Director.json(director.tools(allowed:nil,includeWeb:false,hasMemory:true,mixPoints:true,dj:turn,listener:false))
      #expect(!background.contains("set_studio") && !background.contains("reserve_opening"))
    }
  }

  @Test func separateFlaggedIntervals() throws {
    func reading(_ start:Double, _ cues:[String]) -> MixReading {
      .init(start:start,tracks:["a","b"],passage:"handoff",level:-12,bass:-18,splitBeats:0,
            driftMS:nil,cues:cues,clipID:UUID())
    }
    let result = try #require(MixMonitor.evidence([reading(11,["dip"]),reading(13,["split"]),reading(15,[])]))
    let json = try #require(JSONSerialization.jsonObject(with:Data(result.utf8)) as? Object)
    #expect(json["at_s"] as? Double == 13)
    #expect(json["checks"] as? [String] == ["split"])
    #expect((json["other_windows"] as? [Object])?.first?["at_s"] as? Double == 11)
    #expect(!result.contains("evidence_id"))
  }

  @Test func conditionalMixUsesEvidenceRampsAndHolds() throws {
    var a = DeckProbe(), b = DeckProbe()
    var kick = Reaction(.init(condition:.kick_conflict,source:1,gain:0,hold_beats:1,ramp_beats:0.25),period:24000)
    var drift = Reaction(.init(condition:.drift,source:1,gain:0,threshold:6),period:24000)
    for frame in stride(from:0,to:84000,by:8) {
      let beat = frame/24000, local = frame%24000
      let delta = 1200+beat*480
      a.sample(.init(repeating:local < 800 ? 0.5 : 0),vocal:.init(repeating:0.3),frame:frame,period:24000)
      b.sample(.init(repeating:(delta..<delta+800).contains(local) ? 0.5 : 0),vocal:.init(repeating:0.2),frame:frame,period:24000)
      if frame % 192 == 0 {
        kick.check(b,source:a,beat:Double(frame)/24000)
        drift.check(b,source:a,beat:Double(frame)/24000)
      }
      if frame == 12000 { #expect(!kick.active && !drift.active) }
    }
    #expect(kick.active && drift.active)
    #expect(abs(b.drift-10) < 5)
    for _ in 0..<3000 { _ = kick.tick() }
    #expect(abs(kick.gain-0.5) < 0.01)
    kick.check(b,source:nil,beat:6)
    #expect(!kick.active)
    for _ in 0..<6000 { _ = kick.tick() }
    #expect(kick.gain == 1)
    var voice = Reaction(.init(condition:.vocal_overlap,source:1,gain:0.15),period:24000)
    voice.check(b,source:a,beat:3.5)
    #expect(voice.active)
    var rule = LocalResponse(condition:.vocal_overlap,source:2,gain:0.2)
    #expect(throws:PlayerIssue.self) { try rule.validate(f.parts[0],all:f.parts) }
    rule.lane = .bass
    #expect(throws:PlayerIssue.self) { try rule.validate(f.parts[0],all:f.parts) }
  }

  @Test func energyResponseActuallyChangesTheRenderedLayer() throws {
    defer { cleanup() }
    let songs = try f.library()
    var a = PassageDraft.Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0)
    a.moves = [.init(beat:0,gain:1),.init(beat:2,gain:1),.init(beat:2.1,gain:0),.init(beat:6,gain:0)]
    let b = PassageDraft.Part(deck:2,id:"b",start:0,end:7,cue_seconds:0.5,loop_beats:1,
       response:.init(condition:.energy_drop,source:1,gain:1,normal_gain:0,hold_beats:2,ramp_beats:0.25))
    let score = try DeckPassage.resolve("energy",.init(parts:[a,b]),songs:songs)
    let out = f.values(try PassagePlayer.excerpt(score,beat:0,seconds:4))
    #expect(f.level(out,at:0.4,hz:700) < 0.01)
    // Layer gain defaults to 35%, multiplied by 70% master trim.
    #expect(abs(f.level(out,at:2.1,hz:700) - 0.2*0.35*0.70) < 0.001)
  }

  @Test func techniqueRetimesAndFallbackChoosesOnlyMatchingLeads() async throws {
    defer { cleanup() }
    let songs = try [f.tone("a",110),f.tone("b",440,bpm:125)]
    let catalog = Catalog(songs,memoryURL:db)
    let s = PassageStudio()
    let lead: Object = ["deck":1,"id":"a","start":0,"end":8,"cue_seconds":1,"lead_beat":0]
    let plain = try await s.compose(["parts":[lead]],library:catalog,active:[:]) { _ in true }
    let name = try await s.repertoire(["action":"save","passage":plain.name,"name":"motif"],library:catalog,active:[:],takes:[:],nextID:"").0
    let id = try #require(name["item"] as? String)
    let bindings: [Object] = [["part":1,"id":"b","cue_seconds":0,"bar_offset":1]]
    let t = try await PassageStudio().compose(["technique":id,"bindings":bindings],library:catalog,active:[:]) { _ in true }
    #expect(t.order == ["b"] && t.draft.length == 8 && abs(t.bpm-125) < 0.05)
    #expect(abs(t.first.cue-1.92)<0.01)
    let layer: Object = ["deck":2,"id":"a","start":2,"end":6,"cue_seconds":2,"stem":"vocals","stem_set":"original"]
    let used = try await s.compose(["parts":[lead,layer],"if_stems_missing":plain.name,"revisit_stems":["a"]],library:catalog,active:[:]) { _ in true }
    #expect(used.name == plain.name && used.fallbackFor != nil)
    #expect(s.drafts[plain.name]?.revisit?.ids == ["a"])
    s.drafts[t.name] = t
    await #expect(throws:PlayerIssue.self) {
      try await s.compose(["parts":[lead,layer],"if_stems_missing":t.name],library:catalog,active:[:]) { _ in true }
    }
  }

  @Test func listenerFeedbackKeepsThePresentedClip() async throws {
    defer { cleanup() }
    let a = try f.tone("a",330)
    let s = PassageStudio(), catalog = Catalog([a],memoryURL:db)
    let recent = s.bank.recent
    let pcm = try RecentMixTests().tone(0.2)
    for _ in 0..<8 { recent.append(pcm,head:Playhead(song:a,bpm:120)) }
    let end = recent.seconds
    let other = try RecentMixTests().tone(-0.1)
    for _ in 0..<4 { recent.append(other,head:Playhead(song:a,bpm:120)) }
    let text = "That was brilliant!"
    #expect(ListenerEvidence.isFeedback(text) && ListenerEvidence.isFeedback("that was awful"))
    #expect(!ListenerEvidence.isFeedback("Play me some good techno"))
    let id = try ListenerEvidence.save(text,at:end,in:recent,db:db,plan:"A loop")
    let clip = try ListenerEvidence.read(id,db:db)
    #expect(clip.ids == ["a"] && clip.start == 0 && f.values(clip.pcm).last == 0.2)
    let note = try #require(MusicMemory(db).recall(query:"listener-feedback",tracks:["a"]).first)
    #expect(note.source.contains(id.uuidString) && note.text.contains("A loop"))
    let args: Object = ["evidence_id":id.uuidString]
    let local = try await s.performanceReview(args,library:catalog,allowance:0,takes:[:])
    #expect(local.1 == nil)
    let listen: Object = ["evidence_id":id.uuidString,"listen":true]
    await #expect(throws:PlayerIssue.self) { try await s.performanceReview(listen,library:catalog,allowance:0,takes:[:]) }
    let heard = try await s.performanceReview(listen,library:catalog,allowance:4,takes:[:])
    #expect(heard.1?.seconds == 4)
    #expect(throws:PlayerIssue.self) { try ListenerEvidence.read(id,db:f.root.appendingPathComponent("other")) }
    var denied = a
    denied.mixIntent.protected = [0..<10]
    recent.append(pcm,head:Playhead(song:denied,bpm:120))
    #expect(throws:PlayerIssue.self) { try ListenerEvidence.save(text,at:recent.seconds,in:recent,db:db,plan:"") }
  }
}

extension StudioUpgradeTests {
  @Test func studioReopensEditsAndExportsWhatPlayed() async throws {
    defer { cleanup() }
    let songs = try f.library(), library = Catalog(Array(songs.values),memoryURL:db)
    let url = f.root.appendingPathComponent("played.wav")
    let log = PerformanceLog()
    let score = try DeckPassage.resolve("actual",.init(parts:f.parts),songs:songs)
    let run = try PassagePlayer(score)
    let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    var settings = fmt.settings
    settings[AVLinearPCMIsNonInterleaved] = false
    var wav: AVAudioFile? = try AVAudioFile(forWriting:url,settings:settings)
    log.begin(url,library:db,root:f.root,multitrack:true)
    var expected = [Float]()
    while run.frame < 96000 {
      let block = try PerformanceWindow.buffer(frames:4096)
      let tap = run.makeCapture(capacity:4096,lanes:run.active)
      let lead = run.lead.channel
      let head = Playhead(song:run.lead.song,position:run.lead.position,bpm:score.bpm,passage:true,leadChannel:lead)
      try run.render(block,limit:96000-run.frame,capture:tap)
      try wav?.write(from:block)
      expected.append(contentsOf:f.values(block))
      log.append(head,frames:Int(block.frameLength),passage:score.name,audio:block,taps:tap,score:score)
    }
    wav = nil
    log.finish(success:true,wait:true)
    let entry = try #require(PerformanceLog.entries(db,root:f.root).first)
    let show = try #require(PerformanceLog.load(entry.id,library:db))
    #expect(show.studioError == nil && show.studio?.sections.count == 1)
    let p = try SetStudio(show,root:f.root)
    let studio = PassageStudio()
    let inspect: Object = ["action":"inspect","recording":entry.id.uuidString]
    let result = try await studio.editSet(inspect,library:library,active:[:],root:f.root)
    #expect((result["sections"] as? [Object])?.count == 1)
    let opened = try await studio.editSet(["action":"open","recording":entry.id.uuidString,"section":1],
      library:library,active:[:],root:f.root)
    #expect(opened["draft"] != nil && studio.drafts.values.first?.draft.parts == f.parts)
    let dir = try p.export(nil,to:f.root,channels:true)
    func values(_ folder:URL,_ name:String,_ frames:Int = 96000) throws -> [Float] {
      let file = try PCMReader(folder.appendingPathComponent(name+".wav"))
      #expect(file.length == frames)
      let buffer = try PerformanceWindow.buffer(frames:frames)
      try file.readExcerpt(from:0,into:buffer)
      return f.values(buffer)
    }
    let master = try values(dir,"Master")
    var sum = [Float](repeating:0,count:master.count)
    for title in ["Deck 1","Deck 2","Deck 3","Deck 4","Sampler","Shared FX"] {
      let audio = try values(dir,title)
      for i in sum.indices { sum[i] += audio[i] }
    }
    func error(_ lhs:[Float], _ rhs:[Float]) -> Float { zip(lhs,rhs).map { abs($0-$1) }.max() ?? 1 }
    let delta = error(expected,master)
    print("Studio 48 kHz master peak absolute error",delta,"export sum",error(sum,master))
    #expect(delta < 0.000001 && error(sum,master) < 0.000001)
    let level = try p.save("Less percussion",base:nil,start:0,end:0.5,deck:4,gain:0,passage:nil)
    let lower = try values(p.export(level,to:f.root,channels:true),"Deck 4")
    #expect(f.level(lower,at:0.1,hz:4000) < 0.001 && f.level(lower,at:0.6,hz:4000) > 0.02)
    #expect(throws:PlayerIssue.self) {
      try p.save("conflict",base:level,start:0.25,end:1,deck:3,gain:0.1,passage:nil)
    }
    let end = try p.save("New close",base:level,start:1,end:nil,deck:nil,gain:nil,passage:score)
    let version = try p.read(end.id.uuidString)
    #expect(version.edits.count == 2)
    #expect(try p.versions().count == 2)
    for song in songs.values { try FileManager.default.removeItem(at:song.url) }
    let other = try values(p.export(version,to:f.root,channels:false),"Master",288000)
    #expect(other.count == 288000 && other.last == 0)
    #expect(try values(dir,"Master") == master)
    try Data().write(to:p.folder.appendingPathComponent("decks.pcm"))
    #expect(throws:PlayerIssue.self) { try p.export(nil,to:f.root,channels:false) }
  }
}

extension StudioUpgradeTests {
  @Test @MainActor func slowDirectorStartsTheReservedTrackExactlyOnce() async throws {
    let domain = "test-reserved-opening-"+UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName:domain))
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer {
      output.setPlaying(false)
      prefs.removePersistentDomain(forName:domain)
      cleanup()
    }
    prefs.set(true,forKey:"folderMode")
    let songs = try f.library()
    var round = 0
    var model = Director(provider:.openAI,model:"fixture",key:"fixture",web:false)
    model.transport = { request in
      round += 1
      if round > 2 { try await Task.sleep(for:.seconds(12)) }
      let name = round == 1 ? "search_library" : "reserve_opening"
      let args: Object = round == 1 ? [:] : ["id":"a","reason":"A complex intro"]
      let call: Object = ["type":"function_call","name":name,"call_id":"a\(round)","arguments":try Director.json(args)]
      let data = try JSONSerialization.data(withJSONObject:["output":[call]])
      return (data,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let clock = OpeningClock(seconds:1)
    let station = Station(defaults:prefs,output:output,openingClock:clock,directorFactory:{ model })
    defer { station.stopDJ() }
    station.catalog = Catalog(Array(songs.values))
    station.send("Play me a house set")
    for _ in 0..<200 where clock.question == nil { try await Task.sleep(for:.milliseconds(5)) }
    try #require(clock.question != nil && !station.audio.playing)
    station.send("no")
    for _ in 0..<400 where !station.audio.playing { try await Task.sleep(for:.milliseconds(10)) }
    #expect(station.audio.playing && station.audio.head.song?.id == "a")
    #expect(!clock.extended && clock.candidate == nil && !clock.waiting)
    #expect(station.lines.filter { $0.text.contains("Starting with ") }.count == 1)
    let first = station.audio.head.playID
    clock.playNow()
    try await Task.sleep(for:.milliseconds(150))
    #expect(station.audio.head.playID == first)
  }
}

extension StudioUpgradeTests {
  @Test func simultaneousDecksSamplerAndReturnReconstructBothChannels() throws {
    defer { cleanup() }
    let songs = try f.library()
    var parts = f.parts
    let pad = try RadioSample.read(try #require(songs["c"]),name:"Tap",stem:nil,start:0,seconds:0.3)
    let pattern = SamplePattern(key:pad.cut.key,hits:[.init(beat:0)],repeat_beats:1)
    parts.append(.init(deck:5,id:"c",start:0,end:8,cue_seconds:0,
      moves:[.init(beat:0,gain:0.3,echo:0.4,reverb:0.2)],sampler:pattern,shared:true))
    parts[3].response = .init(condition:.drift,source:1,gain:0.3)
    let draft = PassageDraft(parts:parts,bus:SharedFX(echo_beats:0.5,feedback:0.7))
    let score = try DeckPassage.resolve("all",draft,songs:songs,samples:[pad.cut.key:pad])
    let run = try PassagePlayer(score)
    let file = f.root.appendingPathComponent("all.pcm")
    let writer = try StudioAudio.Writer(file)
    var expected = [SIMD2<Float>]()
    let block = try PerformanceWindow.buffer(frames:4096)
    let start = Date()
    while run.frame < run.total {
      let taps = run.makeCapture(capacity:4096,lanes:run.active)
      let leader = run.lead.channel
      try run.render(block,capture:taps)
      try writer.append(block,taps:taps,lead:leader)
      let ch = try #require(block.floatChannelData)
      for i in 0..<Int(block.frameLength) { expected.append(.init(ch[0][i],ch[1][i])) }
    }
    let stamp = try writer.finish()
    print("Studio render + capture • 5 seconds, four decks, sampler, effects:", Date().timeIntervalSince(start),"seconds")
    let source = try StudioAudio.Reader(file,version:stamp,frames:expected.count)
    var peak = Float.zero, levels = [Float](repeating:0,count:7)
    for original in expected {
      let x = try source.next()
      var sum = SIMD2<Float>.zero
      for channel in 1...6 {
        let value = SIMD2(x[2*channel],x[2*channel+1])
        sum += value
        levels[channel] = max(levels[channel],abs(value.x),abs(value.y))
      }
      peak = max(peak,abs(original.x-sum.x),abs(original.y-sum.y))
    }
    print("Six active channels • peaks",levels.dropFirst(),"peak sum error",peak)
    #expect(peak < 0.000001)
    #expect(levels.dropFirst().allSatisfy { $0 > 0.001 })
    #expect(throws:PlayerIssue.self) { try source.next() }
  }

  @Test func protectedAudioAndPartialWritesCannotLeaveAUsableSidecar() throws {
    defer { cleanup() }
    let song = try f.tone("a",440)
    let buffer = try PerformanceWindow.buffer(frames:4096)
    for protected in [true,false] {
      var show = PerformanceLog.Show(file:"test.wav")
      show.frames = protected ? 4096 : 8192
      let writer = StudioArchive(show:show,root:f.root)
      writer.submit(buffer,taps:nil,head:Playhead(song:song),first:0,protected:protected,score:nil,moves:[])
      writer.finish(&show)
      #expect(show.studio == nil && show.studioError != nil)
      #expect(!FileManager.default.fileExists(atPath:writer.folder.path))
    }
  }
}
