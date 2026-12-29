import AVFoundation
import Testing
@testable import FourFourRadio

struct GrooveboxTests {
  let fx = PassageTests()
  let root: Object = ["id":"a","start":0,"end":8,"deck":1,"cue_seconds":1,"lead_beat":0]
  func pad(_ key: String) -> Object {
    ["deck":5,"start":0,"end":8,"sampler":["key":key]]
  }
  func instrument(_ studio: PassageStudio, _ args: Object, _ library: Catalog = Catalog([])) async throws -> RadioSample {
    let json = try await studio.groovebox(args,library:library,active:[:])
    let row = try #require(try JSONSerialization.jsonObject(with:Data(json.utf8)) as? Object)
    let key = try #require(row["key"] as? String)
    #expect(row["id"] == nil)
    return try #require(studio.pads[key])
  }

  @Test func presetsAndModelSuppliedAudioAreReproducible() async throws {
    let studio = PassageStudio()
    var lengths = Set<Int>()
    for voice in DrumPatch.Voice.allCases {
      let p = DrumPatch(voice:voice)
      let a = try p.render(), b = try p.render()
      #expect(a.elementsEqual(b))
      #expect(try RadioSample.checkedPeak(a) < 0.8)
      lengths.insert(a.count)
    }
    #expect(lengths.count >= 8)
    let patch: Object = ["wave":[0,0.3,0.8,-1],"hz":330,"drive":0.24,"decay_ms":130]
    let sound = try await instrument(studio,["name":"Short","patch":patch])
    let longer = try await instrument(studio,["based_on":sound.cut.key,"patch":["decay_ms":300]])
    #expect(longer.frames.count > sound.frames.count && sound.cut.key != longer.cut.key)
    #expect(longer.cut.patch?.wave == sound.cut.patch?.wave && longer.cut.patch?.hz == 330)
    // A short bipolar impulse with a silent tail, not a sustained 4 kHz tone.
    let data = Data([0,64,0,192]) + Data(repeating:0,count:636)
    let pcm: Object = ["pcm16":data.base64EncodedString(),"sample_rate":8000]
    let sample = try await instrument(studio,["name":"Raw","patch":pcm])
    #expect(sample.frames.count == 1920 && sample.frames[0].x > 0.48 && sample.frames[6].x < -0.48)
    let summary = try await studio.groovebox(["based_on":sample.cut.key],library:Catalog([]),active:[:])
    #expect(!summary.contains(data.base64EncodedString()) && summary.contains("pcm_bytes"))
    #expect(sample.cut.trackIDs.isEmpty)
  }

  @Test func gridsChokesPanSwingTimingAndRevision() async throws {
    let studio = PassageStudio()
    let lanes: [Object] = [
      ["name":"open","sound":"open_hat","grid":"X...","choke":"metal","pan":-1],
      ["name":"short","sound":"hat","grid":".x..","choke":"metal","pan":1]]
    let first = try await instrument(studio,["name":"Hats","beats":2,"lanes":lanes,"swing":1])
    #expect(first.frames.count == 48000)
    #expect(first.rhythm?.attacks == [0,8000,24000,32000])
    #expect(first.frames.prefix(7900).allSatisfy { $0.y == 0 })
    #expect(first.frames[8000..<24000].allSatisfy { $0.x == 0 })
    #expect(first.frames[8100..<9000].contains { abs($0.y) > 0.03 })
    let replacement: Object = ["name":"open","sound":"tom","grid":"X.3.","gain":0.9]
    let second = try await instrument(studio,["based_on":first.cut.key,"lanes":[replacement],"remove":["short"]])
    #expect(second.rhythm?.attacks == [0,12000,24000,36000])
    #expect(first.cut.loop?.lanes.count == 2 && second.cut.loop?.lanes.count == 1)
    #expect(studio.pads[first.cut.key]?.frames.elementsEqual(first.frames) == true)
    let third = try await instrument(studio,["based_on":first.cut.key,"bpm":150])
    #expect(third.rhythm?.attacks == [0,6400,19200,25600])
    #expect(first.frames.prefix(6000).elementsEqual(third.frames.prefix(6000)))
    let lane: Object = ["name":"voice","sound":"snare","root":"C4","repeat_beats":1,
      "hits":[["beat":0.5,"note":"F4","gate":0.125,"from_cycle":1,"until_cycle":3,"reverse":true] as Object]]
    let pitched = try await instrument(studio,["name":"Answer","lanes":[lane]])
    #expect(pitched.rhythm?.attacks == [36000,60000])
    #expect(pitched.frames[39000..<60000].allSatisfy { $0 == .zero })
  }

  @Test func cutsPatchesAndPatternsSurviveBothStoresAndRespectProtectedCues() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library(), lib = Catalog(Array(songs.values),memoryURL:fx.root.appendingPathComponent("test.db"))
    let studio = PassageStudio()
    _ = try await studio.samples(SamplerTests().capture,library:lib,active:[:],allowance:0,known:{ $0=="b" })
    let key = try #require(studio.bank.saved.first?.key)
    let patch = try await instrument(studio,["name":"Deep","patch":["voice":"kick","hz":42] as Object])
    let lanes: [Object] = [["name":"kick","sound":patch.cut.key,"grid":"X..."],
                           ["name":"cut","sound":key,"grid":"..x."]]
    let audio = try await instrument(studio,["name":"Kit","lanes":lanes,"bpm":96],lib)
    let loop = audio.cut.key
    #expect(audio.cut.trackIDs == ["b"])
    let plan = try await studio.compose(["parts":[root,pad(loop)],"save_as":"Kit phrase"],library:lib,active:[:],known:{$0=="a"})
    #expect(plan.clips[1].sample?.frames.count == 96000)
    #expect(plan.clips[1].part.sampler?.repeat_beats == 4)
    #expect(audio.frames.count == 120000)
    let data = try JSONEncoder().encode([audio.cut])
    #expect(!String(decoding:data,as:UTF8.self).contains(fx.root.path))
    let bank = RadioSampleBank(try JSONDecoder().decode([RadioSampleBank.Cut].self,from:data))
    let fresh = PassageStudio(bank:bank)
    let restored = try await fresh.pad(loop,library:lib,active:[:])
    #expect(restored.frames.elementsEqual(audio.frames))
    let variant = try await instrument(fresh,["based_on":loop,"swing":0.5],lib)
    #expect(variant.cut.trackIDs == ["b"])
    let phrase = PassageStudio(bank:RadioSampleBank(phrases:studio.bank.persistentPhrases))
    let recalled = try await phrase.compose(["recall":"Kit phrase"],library:lib,active:[:],known:{_ in false})
    #expect(recalled.order == ["a"])
    #expect(recalled.clips[1].sample?.frames == plan.clips[1].sample?.frames)
    let item = try await studio.repertoire(["action":"save","name":"Test","passage":plan.name],
      library:lib,active:[:],takes:[:],nextID:"").0
    let id = try #require(item["item"] as? String)
    let entry = try Repertoire(lib).read(id)
    #expect(Set(entry.credits.keys) == ["a","b"])
    let another = PassageStudio()
    _ = try await another.repertoire(["action":"recall","item":id],library:lib,active:[:],takes:[:],nextID:"")
    let score = try #require(another.drafts.values.first)
    #expect(score.clips[1].sample?.frames == plan.clips[1].sample?.frames)
    var protected = try #require(songs["b"])
    protected.mixIntent.enterAfter = 3
    #expect(throws:PlayerIssue.self) { try score.checkDirections(["b":protected]) }
    await #expect(throws:PlayerIssue.self) {
      try await studio.compose(["parts":[root,pad(loop)]],library:lib,active:["b":protected],known:{_ in true})
    }
    try FileManager.default.removeItem(at:songs["b"]!.url)
    await #expect(throws:(any Error).self) {
      try await PassageStudio(bank:bank).pad(loop,library:lib,active:[:])
    }
  }

  @Test func strictLimitsAndNoImplicitUploads() async throws {
    let studio = PassageStudio()
    let invalid: [Object] = [
      ["patch":["voice":"bad"]],["patch":["voice":"hat","decay_ms":10000] as Object],
      ["patch":["voice":"kick","path":"/tmp/no"]],["patch":["wave":[0,0,0,0]]],
      ["patch":["pcm16":"bad","sample_rate":8000] as Object],
      ["patch":["pcm16":Data(repeating:42,count:16386).base64EncodedString(),"sample_rate":48000] as Object],
      ["lanes":[["name":"missing","sound":"missing","grid":"x..."]]],
      ["lanes":[["name":"empty","sound":"kick","grid":"...."]]],
      ["lanes":[["name":"typo","sound":"kick","grid":"xx?x"]]],
      ["lanes":[["name":"huge","sound":"hat","grid":"X","step_beats":0.000001] as Object]],
      ["lanes":[["name":"bad","sound":"hat","hits":[["beat":55]]] as Object]],
      ["lanes":[["name":"a","sound":"hat","grid":"X..."],["name":"a","sound":"snare","grid":"...."]]],
      ["lanes":[["name":"a","sound":"hat","grid":"X...","choke":"h"],["name":"b","sound":"open_hat","grid":"X...","choke":"h"]]],
      ["lanes":[["name":"a","sound":"kick","grid":"x..."]],"beats":17]]
    for bad in invalid {
      await #expect(throws:PlayerIssue.self) {
        try await instrument(studio,bad.merging(["name":"Invalid"]){ _,v in v })
      }
    }
    #expect(studio.bank.saved.isEmpty)
    let slow = try await instrument(studio,["name":"Slow","beats":16,"bpm":40,"lanes":[["name":"h","sound":"hat","grid":"x..."]]])
    let key = slow.cut.key
    await #expect(throws:PlayerIssue.self) {
      try await studio.samples(["hear_key":key],library:Catalog([]),active:[:],allowance:0,known:{_ in false})
    }
    let result = try await studio.samples(["hear_key":key,"start_seconds":12,"seconds":1.2],
      library:Catalog([]),active:[:],allowance:2,known:{_ in false})
    let clip = try #require(result.1)
    #expect(clip.seconds == 2 && clip.trackIDs.isEmpty)
    _ = try AudioComparison.Batch([clip],turn:1)
  }
}
