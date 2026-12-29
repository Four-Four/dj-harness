import AppKit
import AVFoundation
import Testing
@testable import FourFourRadio

struct SetQualityTests {
  @Test func repeatAttacksAndDriftAreSeparated() {
    func check(_ offsets:[Int]) -> (Int,Int?) {
      var e = Array(repeating:Float(0),count:1000)
      for v in offsets { e[v] = 1 }
      return MixReading.timing(e,bpm:120)
    }
    let grid = (0..<8).map { 5+$0*125 }
    #expect(check(grid).0 == 0 && check(grid).1 == nil)
    #expect(check(grid+grid.map { $0+10 }).0 == 8)
    #expect(check(grid+grid.map { $0+62 }).0 == 0)
    #expect(check((0..<7).map { 5+$0*127 }).1 == 48)
    #expect(check([]).0 == 0 && check([]).1 == nil)
  }

  @Test func aBassTailAloneIsNotASecondAttack() {
    // Damped, falling-frequency bursts. Keep the real detector's 4 ms
    // bins, including oscillation in the power during one sustained hit.
    func energy(hz: Double, decay: Double, second: Int, vol: Double, drift:Int) -> [Float] {
      var result = [Float](repeating:0,count:1000)
      var low = 0.0
      func kick(_ n:Int) -> Double {
        if n < 0 { return 0 }
        let t = Double(n)/48000.0
        return sin(2*Double.pi*(hz*t+0.85*(1-exp(-t/0.009))))*exp(-t/decay)
      }
      for n in 0..<192000 {
        let offset = n%(24000+drift*48)
        let sample = kick(offset) + vol*kick(offset-second*48)
        low += (sample-low)*0.016
        result[n/192] += Float(low*low)
      }
      return result
    }
    for hz in [43.0,63,95] {
      let one = MixReading.timing(energy(hz:hz,decay:0.085,second:0,vol:0,drift:0),bpm:120)
      #expect(one.split == 0 && one.drift == nil)
      let two = MixReading.timing(energy(hz:hz,decay:0.014,second:64,vol:0.9,drift:0),bpm:120)
      #expect(two.split >= 6)
    }
    let shifted = MixReading.timing(energy(hz:63,decay:0.035,second:0,vol:0,drift:8),bpm:120)
    #expect((shifted.drift ?? 0) >= 40)
  }

  @Test func quietBassAndProtectedMaster() async throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    let deck = try f.tone("bass",90)
    let pcm = try PerformanceWindow.buffer(frames:192000)
    pcm.frameLength = 192000
    for i in 0..<192000 {
      let x = Float(sin(Double(i)*2*Double.pi*90/48000))
      for c in 0..<2 { pcm.floatChannelData![c][i] = x*0.6 }
    }
    let a = try #require(MixReading.measure(.init(pcm:pcm,start:0,ids:[],moments:[]),bpm:120))
    #expect(a.cues.isEmpty)
    let quiet = try PerformanceWindow.buffer(frames:192000)
    quiet.frameLength = 192000
    for c in 0..<2 { quiet.floatChannelData![c].update(repeating:0,count:192000) }
    let b = try #require(MixReading.measure(.init(pcm:quiet,start:2,ids:[],moments:[]),bpm:120,previous:a))
    #expect(b.cues.contains("bass dip") && b.cues.contains("level dip"))
    let recent = RecentMix()
    var head = Playhead(song:deck,bpm:120)
    recent.append(pcm,head:head)
    for _ in 0..<100 where recent.monitor.recent.isEmpty { try await Task.sleep(for:.milliseconds(20)) }
    #expect(recent.monitor.recent.count == 1)
    head.song?.mixIntent.protected = [0..<5]
    recent.append(pcm,head:head)
    for _ in 0..<100 where !recent.monitor.recent.isEmpty { try await Task.sleep(for:.milliseconds(20)) }
    #expect(recent.monitor.recent.isEmpty)
    #expect(throws:PlayerIssue.self) { try recent.review(start:4,seconds:2) }
  }

  @Test func renamesKeepTheTimelineAndRejectReplacements() throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    var song = try f.tone("recorded",330)
    let wav = f.root.appendingPathComponent("Original.wav")
    try FileManager.default.moveItem(at:song.url,to:wav)
    song.url = wav
    var show = PerformanceLog.Show(file:song.url.lastPathComponent)
    show.version = RadioAnalysisCache.FileVersion(song.url,followLinks:false)
    let path = f.root.appendingPathComponent("Renamed.wav")
    try FileManager.default.moveItem(at:song.url,to:path)
    #expect(PerformanceLog.locate(show,root:f.root)?.resolvingSymlinksInPath() == path.resolvingSymlinksInPath())
    let other = f.root.appendingPathComponent("Other.wav")
    try FileManager.default.linkItem(at:path,to:other)
    #expect(PerformanceLog.locate(show,root:f.root) == nil)
    try FileManager.default.removeItem(at:other)
    try FileManager.default.copyItem(at:path,to:song.url)
    #expect(PerformanceLog.locate(show,root:f.root) == nil)
    try FileManager.default.removeItem(at:song.url)
    try FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSince1970:1)],ofItemAtPath:path.path)
    #expect(PerformanceLog.locate(show,root:f.root) == nil)
  }

  @Test func storageCountsOnlyCompleteCurrentSetsButIncludesAllBytes() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:root) }
    #expect(try StemStorage.inspect(root).names.isEmpty)
    let sample = try StemSet(["model":"bs_roformer","start_seconds":1,"seconds":6])
    for spec in [StemSet.bs,StemSet.fine,sample] {
      let folder = root.appendingPathComponent(spec.key)
      try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
      try JSONEncoder().encode(spec).write(to:folder.appendingPathComponent("set.json"))
      for part in spec.model.parts where spec != .fine || part != "vocals" {
        try Data(repeating:8,count:2048).write(to:folder.appendingPathComponent(part+".wav"))
      }
    }
    let result = try StemStorage.inspect(root)
    #expect(result.names == ["BS-RoFormer"] && result.whole["BS-RoFormer"] == 1)
    #expect(result.extracts["BS-RoFormer"] == 1 && result.used > 0)
    #expect(try StemBudget.used(root) == result.used)
  }

  @Test func staleChecksNeverFollowARepeat() throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    let db = try MusicMemory(f.root.appendingPathComponent("test.sqlite"))
    try db.recordMix(from:"a",to:"b",style:"Passage",finish:150,checks:#"{"rms_db":-13}"#)
    #expect(try db.playedChecks("a","b")?["rms_db"] as? Int == -13)
    #expect(try db.playedChecks("b","a") == nil)
    try db.recordMix(from:"a",to:"b",style:"Fade",finish:90)
    #expect(try db.playedChecks("a","b") == nil)
  }

  @Test func compactResultsPreserveDataAndResetEachTurn() throws {
    var delivery = ToolDelivery()
    let rows = (0..<32).map { i -> Object in
      ["start_seconds":2*i,"low_dbfs":-25,"rms_dbfs":-20,"drum_dbfs":-26,"pitch_share":0.5,"attacks":8]
    }
    let raw = try Director.json(["windows":rows,"id":"a"])
    let text = delivery.compact("inspect_region",raw,args:[:])
    print("32 bar map \(raw.utf8.count) -> \(text.utf8.count) bytes")
    #expect(text.count < raw.count/2)
    #expect(delivery.read(["result":1]) == raw)
    #expect(ToolDelivery().read(["result":1]) != raw)
    let status = try Director.json(["rendering_parts":rows,"render_beat":10])
    #expect(delivery.compact("deck_status",status,args:[:]) == status)
    let changed = try Director.json(["rendering_parts":rows,"render_beat":15])
    let delta = delivery.compact("deck_status",changed,args:[:])
    #expect(delta.contains("unchanged_since") && delta.contains("15"))
    #expect(delivery.read(["result":2]) == changed)
    let repeatMap = delivery.compact("inspect_region",raw,args:[:])
    #expect(repeatMap == #"{"identical_to_local_result":1}"#)
    let edited = raw.replacingOccurrences(of:"-25",with:"-24")
    #expect(!delivery.compact("inspect_region",edited,args:[:]).contains("identical_to"))
    #expect(delivery.read(["result":3]) == edited)
    delivery.newContext()
    #expect(!delivery.compact("inspect_region",raw,args:[:]).contains("identical_to"))
    #expect(delivery.read(["result":4]) == raw && delivery.read(["result":1]) == raw)
    #expect(delivery.compact("deck_status",status,args:[:]) == status)
  }

  @Test func sameBeatRevisionMeasuresWhatActuallyChanged() async throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    let songs = try f.library()
    let base = try DeckPassage.resolve("base",.init(parts:f.parts),songs:songs)
    let checks = RehearsalChecks()
    let a = try await checks.take(base,beat:1,seconds:2,monitor:nil)
    let cached = try await checks.take(base,beat:1,seconds:2,monitor:nil)
    #expect(a.pcm === cached.pcm)
    let other = try DeckPassage.resolve("same",base.draft,songs:songs)
    let same = try await checks.verify(other,base:base)
    #expect(same?["status"] as? String == "no measurable difference")
    let draft = try base.draft.edited([["part":1,"move":["beat":1,"gain":0.2] as Object]])
    let edited = try DeckPassage.resolve("new",draft,songs:songs)
    let change = try await checks.verify(edited,base:base)
    #expect(change?["status"] as? String == "changed")
  }

  @Test @MainActor func earlyStartKeepsPlanningAndCannotPlayTwice() async throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    let a = try f.tone("a",220), b = try f.tone("b",330)
    var director = Director(provider:.openAI, model:"fixture",key:"test",web:false)
    var round = 0
    director.transport = { request in
      round += 1
      let body = try #require(try JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let prompt = try Director.json(body)
      #expect(prompt.contains("start_opening"))
      let name: String, args: Object
      switch round {
      case 1: (name,args) = ("search_library",[:])
      case 2,3: (name,args) = ("start_opening",["id":"a"])
      default: (name,args) = ("choose_tracks",["ids":["b"],"timing":"now"])
      }
      let call: Object = ["type":"function_call","name":name,"call_id":"c\(round)","arguments":try Director.json(args)]
      let data = try JSONSerialization.data(withJSONObject:["output":[call]])
      return (data,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    var starts = [String]()
    let turn = DJTurn(messages:[],playing:false,startOpening:{ songs,players in
      let song = try #require(songs.first)
      #expect(songs.count == 1 && players.isEmpty)
      starts.append(song.id)
      return Playhead(song:song)
    })
    let choice = try await director.select(catalog:Catalog([a,b]),instructions:["Play music now"],notes:"",
                                         history:[],current:nil,excluded:[],dj:turn)
    #expect(starts == ["a"] && choice.ids == ["b"] && choice.timing == .queued)
    #expect(round == 4)
  }
}
