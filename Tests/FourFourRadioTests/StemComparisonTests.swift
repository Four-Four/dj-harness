// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

extension PassageTests {
  @Test func separationUpgradePrefersTheFullSetAndPreservesExistingSounds() async throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let songs = try library(), a = try #require(songs["a"])
    let original = try #require(songs["d"]?.url)
    let folder = try StemSet.directory(a.url)
    defer { try? FileManager.default.removeItem(at:folder) }
    let legacy = { (_:URL) in ["vocals":original] }
    let old = try RadioSample.read(a,name:"Original",stem:"vocals",start:1,seconds:1,stems:legacy)
    let parts = [Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0),
                 Part(deck:2,id:"a",start:0,end:8,cue_seconds:2,stem:"vocals")]
    let before = try DeckPassage.resolve("old",.init(parts:parts),songs:songs,stems:legacy)
    #expect(before.draft.parts[1].stem_set == "original")
    for set in [StemSet.fine,StemSet.bs] {
      let dir = folder.appendingPathComponent(set.key)
      try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
      for part in set.model.parts {
        try FileManager.default.copyItem(at:songs[set == .fine ? "b":"c"]!.url,to:dir.appendingPathComponent(part+".wav"))
      }
      try JSONEncoder().encode(set).write(to:dir.appendingPathComponent("set.json"))
    }
    let key = StemSet.preferred.key
    let current = try RadioSample.read(a,name:"New",stem:"vocals",start:1,seconds:1,stems:legacy)
    #expect(current.cut.stem_set == key && current.frames != old.frames)
    let recall = try RadioSample.read(a,name:"Original",stem:"vocals",start:1,seconds:1,saved:old.cut,stems:legacy)
    #expect(recall.frames == old.frames)
    let previous = try RadioSample.read(a,name:"Old",stem:"vocals",start:1,seconds:1,stemSet:"original",stems:legacy)
    #expect(previous.frames == old.frames)
    let frozen = try DeckPassage.resolve("replay",before.draft,songs:songs,stems:legacy)
    #expect(frozen.clips[1].source.url == original)
    let after = try DeckPassage.resolve("new",.init(parts:parts),songs:songs,stems:legacy)
    #expect(after.draft.parts[1].stem_set == key)
    let jobs = RadioStems(lookup:{ _ in ["vocals":original] },preferred:.preferred,render:{ _ in [:] },report:{ _ in })
    let status = await jobs.request(a,checkOnly:false)
    #expect(status.contains("Ready") && status.contains(key))
    let plain = await jobs.request(a,checkOnly:true,original:true)
    #expect(!plain.contains(key) && plain.contains("Ready"))
    #expect(RadioStems.method(RadioStems.available(a.url)) == StemSet.preferred.name)
    var move = parts[0]
    move.stem_moves = [StemMove(stem:.drums,beat:0,gain:0)]
    let automated = try DeckPassage.resolve("lane",.init(parts:[move]),songs:songs)
    #expect(automated.draft.parts[0].stem_set == key)
    let clear = try automated.draft.edited([["part":1,"stem_moves":[] as [Object]]])
    #expect(clear.parts[0].stem_set == nil)
  }

  @Test func separationRequestIdentity() throws {
    #expect(try StemSet.request([:]) == nil)
    #expect(try StemSet.request(["model":"default"]) == nil)
    for args: Object in [["model":"../foo"], ["model":"sam_audio","target":"vocal"],
                         ["model":"mel_roformer","target":"vocal"], ["model":"sam_audio","start_seconds":0,"seconds":4],
                         ["model":"bs_roformer","seconds":1], ["model":"htdemucs_ft","start_seconds":true,"seconds":5],
                         ["model":"default","start_seconds":1,"seconds":1]] {
      #expect(throws:PlayerIssue.self) { try StemSet.request(args) }
    }
    let variants: [Object] = [
      ["model":"sam_audio","start_seconds":0,"seconds":4,"target":"clap"],
      ["model":"sam_audio","start_seconds":0,"seconds":4,"target":"cowbell"],
      ["model":"sam_audio","start_seconds":1,"seconds":4,"target":"cowbell"],
      ["model":"htdemucs_ft"], ["model":"bs_roformer"], ["model":"mel_roformer"],
      ["model":"htdemucs_ft","start_seconds":0,"seconds":4]
    ]
    let sets = try variants.map(StemSet.init)
    #expect(Set(sets.map(\.key)).count == variants.count)
    #expect(try StemSet(["target":" clap ","start_seconds":0.0,"seconds":4.0,"model":"sam_audio"]).key == sets[0].key)
  }

  @Test func separationVersionsAreAudibleAndRecallable() async throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let songs = try library(), a = try #require(songs["a"])
    let folder = try StemSet.directory(a.url)
    defer { try? FileManager.default.removeItem(at:folder) }
    let mel = try StemSet(["model":"mel_roformer","start_seconds":1,"seconds":7])
    let bs = try StemSet(["model":"bs_roformer"])
    // Each mock separator produces a different frequency at the same cue.
    for (spec,name) in [(mel,"b"),(bs,"c")] {
      let dir = folder.appendingPathComponent(spec.key)
      try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
      let file = try #require(songs[name]?.url)
      for stem in spec.model.parts {
        try FileManager.default.copyItem(at:file,to:dir.appendingPathComponent(stem+".wav"))
      }
      try JSONEncoder().encode(spec).write(to:dir.appendingPathComponent("set.json"))
    }
    #expect(StemSet.list(a.url).count == 2)
    #expect(throws:PlayerIssue.self) { try StemSet.open("../"+bs.key,a.url) }
    #expect(throws:PlayerIssue.self) { try StemSet.open(bs.key,songs["d"]!.url) }
    let jobs = RadioStems(lookup:{ _ in [:] },render:{ _ in [:] },report:{ _ in })
    let status = await jobs.request(a,checkOnly:true,set:mel)
    #expect(status.contains("Ready") && status.contains(mel.key))
    let studio = PassageStudio(), lib = Catalog(Array(songs.values))
    var check: Object = ["id":"a","choices":[["stem":"full"],["stem_set":mel.key,"stem":"vocals"],
                                             ["stem_set":bs.key,"stem":"vocals"]],
                         "start_seconds":2,"seconds":1,"listen":true]
    func compare(_ seconds:Int) async throws -> (String,AudioComparison.Passage?) {
      try await studio.perform("compare_stems",args:check,dj:DJTurn(messages:[],playing:true),library:lib,
                               active:[:],allowance:seconds,known:{ $0 == "a" })
    }
    await #expect(throws:PlayerIssue.self) { try await compare(2) }
    let (receipt,audio) = try await compare(3)
    let clip = try #require(audio)
    #expect(clip.seconds == 3 && receipt.contains(mel.key) && receipt.contains(bs.key))
    let encoded = try #require(clip.part["audio_url"] as? String)
    let raw = try #require(Data(base64Encoded:String(encoded.split(separator:",").last!)))
    let stream = raw.withUnsafeBytes { $0.bindMemory(to:Int16.self).map { Float($0)/32768 } }
    for (i,hz) in [100.0,700,1200].enumerated() {
      #expect(level(stream,at:Double(i)+0.2,hz:hz,sampleRate:stream.count/3) > 0.05)
    }
    // Also exercise the actual provider payload. No network calls.
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var turn = 0
    var short = check
    short["seconds"] = 0.25
    director.transport = { request in
      turn += 1
      let data = try #require(request.httpBody)
      let body = try #require(JSONSerialization.jsonObject(with:data) as? Object)
      let instructions = try AstraPayload.developer(body)
      #expect(instructions.contains("compare_stems") && instructions.contains("sam_audio"))
      let tools = try #require(body["tools"] as? [Object])
      let names = tools.compactMap { $0["name"] as? String }
      #expect(names.contains("request_stems") && names.contains("compare_stems"))
      let raw = String(decoding:data,as:UTF8.self)
      #expect(!raw.contains(folder.lastPathComponent))
      let input = try #require(body["input"] as? [Object])
      let audio = input.flatMap { $0["content"] as? [Object] ?? [] }.compactMap { $0["audio_url"] as? String }
      let name: String, args: Object
      switch turn {
      case 1:
        name = "request_stems"
        args = ["id":"a","model":"mel_roformer","start_seconds":1,"seconds":7,"check_only":true]
      case 2:
        #expect(raw.contains(mel.key) && audio.isEmpty)
        name = "compare_stems"
        args = short
      case 3:
        #expect(audio.count == 1 && raw.contains("in_order") && raw.contains(bs.key))
        name = "sample_bank"
        args = ["id":"a","name":"Choice","stem_set":bs.key,"stem":"piano","start_seconds":2,"seconds":1]
      case 4:
        #expect(raw.contains("Choice") && audio.isEmpty)
        name = "reply"
        args = ["message":"Ready"]
      default: throw PlayerIssue("Unexpected request")
      }
      let call:Object = ["type":"function_call","name":name,"call_id":"\(turn)","arguments":try Director.json(args)]
      return (try JSONSerialization.data(withJSONObject:["output":[call]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let bank = RadioSampleBank()
    let response = try await director.select(catalog:lib,instructions:[],notes:"",history:[],current:a,
      excluded:["a"],clipSeconds:1,mixPoints:true,dj:.init(messages:[],playing:true,stems:jobs,sampleBank:bank))
    #expect(response.replyOnly && turn == 4 && bank.saved.first?.stem_set == bs.key)
    check["listen"] = false
    let local = try await compare(0)
    #expect(local.1 == nil && local.0.contains("levels"))
    check["start_seconds"] = 0
    await #expect(throws:PlayerIssue.self) { try await compare(3) }

    let pad = try RadioSample.read(a,name:"Piano",stem:"piano",start:2,seconds:1,stemSet:bs.key)
    let cut = try JSONDecoder().decode(RadioSample.Cut.self,from:JSONEncoder().encode(pad.cut))
    let saved = try RadioSample.read(a,name:cut.name,stem:cut.stem,start:2,seconds:1,saved:cut)
    #expect(saved.cut.stem_set == bs.key && saved.frames == pad.frames)
    #expect(throws:PlayerIssue.self) { try RadioSample.read(a,name:"wrong",stem:"guitar",start:2,seconds:1,stemSet:mel.key) }
    var parts = [Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0),
                 Part(deck:2,id:"a",start:0,end:8,cue_seconds:2,stem:"vocals",stem_set:mel.key)]
    let score = try DeckPassage.resolve("sep",.init(parts:parts),songs:songs)
    let sound = values(try PassagePlayer.excerpt(score,beat:0,seconds:2))
    #expect(level(sound,at:0.3,hz:700) > 0.03 && level(sound,at:0.3,hz:1200) < 0.001)
    let mute = StemLane.allCases.filter { $0 != .bass }.map { StemMove(stem:$0,beat:0,gain:0) }
    var layer = Part(deck:2,id:"a",start:0,end:8,cue_seconds:2,loop_beats:2,stem_set:bs.key,stem_moves:mute)
    let loop = try DeckPassage.resolve("automation",.init(parts:[parts[0],layer]),songs:songs)
    let looped = values(try PassagePlayer.excerpt(loop,beat:0,seconds:3))
    #expect(level(looped,at:2.3,hz:1200) > 0.03 && level(looped,at:2.3,hz:700) < 0.001)
    layer.stem_set = mel.key
    #expect(throws:PlayerIssue.self) { try DeckPassage.resolve("two",.init(parts:[parts[0],layer]),songs:songs) }
    let rows = try #require(studio.sourceInfo(["ids":["a"]],library:lib,known:{ _ in true })["sources"] as? [Object])
    let versions = try #require(rows[0]["stem_sets"] as? [Object])
    #expect(Set(versions.compactMap { $0["stem_set"] as? String }) == [mel.key,bs.key])
    parts[1].cue_seconds = 7
    #expect(throws:PlayerIssue.self) { try DeckPassage.resolve("late",.init(parts:parts),songs:songs) }
    try FileManager.default.removeItem(at:folder.appendingPathComponent(mel.key+"/vocals.wav"))
    #expect(StemSet.list(a.url).count == 1)
    #expect(throws:PlayerIssue.self) { try StemSet.open(mel.key,a.url) }
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970:1)],ofItemAtPath:a.url.path)
    #expect(StemSet.list(a.url).isEmpty)
  }

  @Test(.enabled(if:ProcessInfo.processInfo.environment["DJ_TEST_SEPARATOR"] != nil))
  func separationOfflineModels() async throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let track = try tone("test",220)
    let script = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Scripts/SeparateAudio.py")
    let selection = ProcessInfo.processInfo.environment["DJ_TEST_SEPARATOR"]!
    for model in StemSet.Model.allCases where selection == "all" || selection == model.rawValue {
      var args:Object = ["model":model.rawValue,"start_seconds":7,"seconds":2]
      if model == .sam { args["target"] = "a sustained low tone" }
      let spec = try StemSet(args)
      try await StemWorker.render(track.url,spec,root:root,worker:script)
      let cached = try StemSet.open(spec.key,track.url,root:root)
      #expect(cached.spec == spec && cached.files.count == model.parts.count)
      // Cache hits must work without executing Python again.
      try await StemWorker.render(track.url,spec,root:root,worker:root)
      var peak:Float = 0
      for file in cached.files.values {
        let reader = try PCMReader(file)
        #expect(reader.length == 22*48000)
        let buf = try #require(AVAudioPCMBuffer(pcmFormat:reader.processingFormat,frameCapacity:48000))
        try reader.read(from:0,into:buf)
        #expect(values(buf).allSatisfy { $0 == 0 })
        try reader.read(from:7*48000,into:buf)
        let data = values(buf)
        #expect(data.count == 48000 && data.allSatisfy(\.isFinite))
        peak = max(peak,data.map(abs).max() ?? 0)
      }
      #expect(peak > 0.000001)
    }
  }
}
