import AVFoundation
import Testing
@testable import FourFourRadio

struct SamplerTests {
  let fx = PassageTests()
  let capture: Object = ["name":"Offbeat","id":"b","start_seconds":1.137,"seconds":0.18]
  let root: Object = ["id":"a","start":0,"end":8,"deck":1,"cue_seconds":1,"lead_beat":0]
  func layer(_ key:String) -> Object {
    let hits: [Object] = [["beat":0.25,"gate":0.2],["beat":1,"reverse":true,"pitch":-5,"velocity":0.5]]
    return ["deck":5,"start":1,"end":7,"sampler":["key":key,"hits":hits,"repeat_beats":2] as Object,
            "moves":[["beat":1,"gain":0.8,"filter":0.2,"echo":0.4,"reverb":0.3]]]
  }

  @Test func exactCropSaveRecallAndMissingSources() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library(), catalog = Catalog(Array(songs.values))
    let studio = PassageStudio()
    let result = try await studio.samples(capture,library:catalog,active:[:],allowance:0,known:{$0=="b"})
    #expect(result.1 == nil && !result.0.contains(fx.root.path))
    let cut = try #require(studio.bank.saved.first)
    let audio = try #require(studio.pads[cut.key])
    #expect(audio.frames.count == 8640 && audio.cut.start_seconds == 1.137)
    let start = Int((1.137*48000).rounded()) % 48000
    let file = try PCMReader(songs["b"]!.url)
    let buf = try #require(AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:8640))
    try file.readExcerpt(from:Int64(48000+start),into:buf)
    #expect(audio.frames[0].x == buf.floatChannelData![0][0])
    #expect(audio.frames[8639].y == buf.floatChannelData![1][8639])
    let saved = try JSONEncoder().encode(studio.bank.saved)
    #expect(!String(decoding:saved,as:UTF8.self).contains(fx.root.path))
    let restored = RadioSampleBank(try JSONDecoder().decode([RadioSampleBank.Cut].self,from:saved))
    let next = PassageStudio(bank:restored)
    let items = try await next.samples([:],library:catalog,active:[:],allowance:0,known:{_ in false})
    #expect(items.0.contains(cut.key))
    let preview = try await next.samples(["hear_key":cut.key],library:catalog,active:[:],allowance:1,known:{_ in false})
    #expect(preview.1?.seconds == 1 && preview.1?.trackIDs == ["b"])
    let reread = try #require(next.pads[cut.key])
    #expect(reread.frames.elementsEqual(audio.frames))
    await #expect(throws:PlayerIssue.self) {
      try await next.samples(["hear_key":cut.key],library:catalog,active:[:],allowance:0,known:{_ in true})
    }
    let score = try await next.compose(["parts":[root,layer(cut.key)]],library:catalog,active:[:],known:{$0=="a"})
    #expect(score.order == ["a"] && score.clips[1].cue == 1.137)
    try FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSince1970:31)],ofItemAtPath:songs["b"]!.url.path)
    await #expect(throws:PlayerIssue.self) {
      _ = try await PassageStudio(bank:restored).pad(cut.key,library:catalog,active:[:])
    }
    let clean = PassageStudio()
    await #expect(throws:PlayerIssue.self) { try await clean.pad(cut.key,library:catalog,active:[:]) }
  }

  @Test func validatesSourcesBoundsConflictsAndTriggerInputs() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    var songs = try fx.library()
    let song = try #require(songs["b"])
    let lib = Catalog(Array(songs.values))
    let studio = PassageStudio()
    await #expect(throws:PlayerIssue.self) {
      try await studio.samples(capture,library:lib,active:[:],allowance:0,known:{_ in false})
    }
    for edit: Object in [["start_seconds":-1],["seconds":0.01],["seconds":9],["start_seconds":21.999],
                         ["name":" "],["seconds":true],["stem":"../../bad"],["url":"file:///other"]] {
      let bad = capture.merging(edit) { _,v in v }
      await #expect(throws:PlayerIssue.self) {
        try await studio.samples(bad,library:lib,active:[:],allowance:0,known:{_ in true})
      }
    }
    let stem = try RadioSample.read(song,name:"Vox",stem:"vocals",start:2,seconds:0.75,
                                    stems:{_ in ["vocals":songs["c"]!.url]})
    let track = try RadioSample.read(song,name:"Full",stem:nil,start:2,seconds:0.75)
    #expect(stem.cut.stem == "vocals" && !stem.frames.elementsEqual(track.frames))
    #expect(studio.bank.saved.isEmpty)
    studio.pads[stem.cut.key] = stem
    let valid = layer(stem.cut.key)
    let good = try await studio.compose(["parts":[root,valid]],library:lib,active:[:],known:{$0=="a"})
    #expect(good.clips[1].part.stem == "vocals")
    for edit: Object in [["deck":1],["lead_beat":3],["loop_beats":4],["sync":true],["id":"a"],["cue_seconds":5]] {
      let bad = valid.merging(edit) { _,v in v }
      await #expect(throws:PlayerIssue.self) {
        try await studio.compose(["parts":[root,bad]],library:lib,active:[:],known:{_ in true})
      }
    }
    for edit: Object in [["hits":[]],["hits":[["beat":0.5],["beat":0.2]]],["hits":[["beat":0,"pitch":13]]],
                         ["hits":[["beat":0,"gate":0]]],["hits":[["beat":3]]],["hits":[["beat":0,"velocity":2]]],
                         ["repeat_beats":0],["swing":1.1],["hits":[["beat":0,"bogus":2]]]] {
      var bad = valid
      bad["sampler"] = (bad["sampler"] as! Object).merging(edit) { _,v in v }
      await #expect(throws:PlayerIssue.self) {
        try await studio.compose(["parts":[root,bad]],library:lib,active:[:],known:{_ in true})
      }
    }
    songs["b"]!.mixIntent.protected = [2.9..<3.1]
    try good.checkDirections(songs) // only protect the actual cut
    songs["b"]!.mixIntent.protected = [2.4..<2.6]
    #expect(throws:PlayerIssue.self) { try good.checkDirections(songs) }
  }

  @Test func triggerAndRetriggerAreSampleAccurateWithSwingPitchReverseAndGate() throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let song = try fx.tone("trigger",350)
    let slice = try RadioSample.read(song,name:"Chop",stem:nil,start:1.123,seconds:0.5)
    let pattern = SamplePattern(key:slice.cut.key,hits:[
      .init(beat:0.25,velocity:0.5,pitch:12,reverse:true,gate:0.25),
      .init(beat:1,pitch:-12),.init(beat:1.5,gate:0.25)
    ],repeat_beats:2,swing:1)
    let beat = 60.0/127
    let seq = try SampleSequence(slice,pattern:pattern,start:3,end:70,beat:beat)
    func frame(_ b:Double) -> Int { Int((b*beat*48000).rounded()) }
    var errors = 0
    for cycle in 0..<33 {
      let base = 3+2*Double(cycle)
      let first = frame(base+1.0/3), gate = frame(base+1.0/3+0.25)
      let second = frame(base+1), third = frame(base+1.5)
      for i in frame(base)..<frame(base+2) {
        let v = seq.sample(i)
        if i < first || (i >= gate && i < second) || i == third-1 || i == third {
          if v != .zero { errors += 1 }
        }
        if i == first+100 && abs(v.x - slice.frames[slice.frames.count-201].x*0.5) > 0.0003 { errors += 1 }
        if i == second+100 && abs(v.y - slice.frames[50].y) > 0.0003 { errors += 1 }
        if i == third+100 && v != slice.frames[100] { errors += 1 }
      }
    }
    #expect(errors == 0)
  }

  @Test func octaveUpRejectsAliasingWhilePreservingPitchOfPassband() throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    func render(_ f: Double) throws -> [Float] {
      let song = try fx.tone("sine-\(Int(f))",f)
      let slice = try RadioSample.read(song,name:"Band",stem:nil,start:0,seconds:1)
      let pattern = SamplePattern(key:slice.cut.key,hits:[.init(beat:0,pitch:12)])
      let seq = try SampleSequence(slice,pattern:pattern,start:0,end:2,beat:0.5)
      return (0..<24000).map { seq.sample($0).x }
    }
    let music = try render(1200)
    let ultrasonics = try render(17000)
    #expect(fx.level(music,at:0.1,hz:2400) > 0.15)
    #expect(fx.level(ultrasonics,at:0.1,hz:14000) < 0.001)
  }

  @Test func mono44100OneShotInStereoHasExactDurationAndDoesNotRepeat() throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    try FileManager.default.createDirectory(at:fx.root,withIntermediateDirectories:true)
    let url = fx.root.appendingPathComponent("one.caf")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:44100,channels:1))
    do {
      let file = try AVAudioFile(forWriting:url,settings:format.settings)
      let buffer = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:44100))
      buffer.frameLength = buffer.frameCapacity
      for i in 0..<44100 { buffer.floatChannelData![0][i] = Float(sin(Double(i)*0.125)*0.2) }
      try file.write(from:buffer)
    }
    let slice = try RadioSample.read(Song(id:"one",title:"Mono",url:url),name:"Hit",stem:nil,start:0.1,seconds:0.125)
    #expect(abs(slice.frames.count-6000) <= 1 && slice.frames.allSatisfy { $0.x == $0.y })
    let sequence = try SampleSequence(slice,pattern:.init(key:slice.cut.key),start:0,end:4,beat:0.5)
    var early: Float = 0, later: Float = 0
    for i in 0..<96000 {
      let x = sequence.sample(i)
      if i < 6000 { early = max(early,abs(x.x)) }
      else { later = max(later,abs(x.x)) }
    }
    #expect(early > 0.15 && later == 0)
  }
}
