// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

struct StemSearchTests {
  let f = PassageTests()

  @Test(arguments:[44100.0,48000.0])
  func findAnIsolatedPhraseWithoutSummingOppositeChannels(rate: Double) throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    var track = try f.tone("song",100)
    let url = f.root.appendingPathComponent("lane.wav")
    let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate:rate,channels:2))
    let block = try #require(AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:AVAudioFrameCount(rate)))
    block.frameLength = block.frameCapacity
    let data = try #require(block.floatChannelData)
    func write(_ start: Int) throws {
      let file = try AVAudioFile(forWriting:url,settings:fmt.settings)
      for t in 0..<22 {
        for i in 0..<Int(rate) {
          let gain = (start..<start+4).contains(t) ? 0.2 : 0.0001
          data[0][i] = Float(gain*sin(Double(i)*2*Double.pi*220/rate))
          data[1][i] = -data[0][i]
        }
        try file.write(from:block)
      }
    }
    try write(4)
    let first = try StemEnvelope.measure(url,cache:f.root,protected:[])
    let regions = try first.phrases(track,bars:2,bpm:123,count:3)
    let hit = try #require(regions.first)
    #expect(hit.start == 4 && hit.end == 8 && hit.active == 100)
    #expect(hit.quietIn && hit.quietOut && hit.first == 4)
    #expect(try first.phrases(track,bars:2,bpm:136,count:1).isEmpty)
    let again = try StemEnvelope.measure(url,cache:f.root,protected:[])
    #expect(again.levels == first.levels)
    track.mixIntent.protected = [3.95..<8.05]
    let filtered = try StemEnvelope.measure(url,cache:f.root,protected:track.mixIntent.protected)
    #expect(try filtered.phrases(track,bars:2,bpm:nil,count:1).isEmpty)
    try write(12)
    let fresh = try StemEnvelope.measure(url,cache:f.root,protected:[])
    #expect(fresh.levels != first.levels)
    #expect(try fresh.phrases(track,bars:2,bpm:nil,count:1).first?.start == 12)
  }

  @Test func aSteadyAverageCannotHideBeatsThatDriftInsideAStemLoop() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    var song = try f.tone("drift",100)
    song.duration = 10
    // Both two-bar regions average 120 BPM. Only the second is steady.
    song.tempoMarks = [(0,100,1),(1.2,150,3),(2,120,1)]
    let grid = BeatAnalysis.grid(for:song)
    #expect(!DeckPassage.fitsSync(grid,from:0,count:8,rate:1,beat:0.5))
    #expect(DeckPassage.fitsSync(grid,from:8,count:8,rate:1,beat:0.5))
    let levels = try StemEnvelope.measure(song.url,cache:nil,protected:[])
    let found = try levels.phrases(song,bars:2,bpm:120,count:3)
    #expect(found.map(\.start) == [2])
  }

  @Test func checkingThePreferredVersionDoesNotClaimAPendingUpgrade() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let song = try f.tone("query",100)
    let jobs = RadioStems(lookup:{ _ in ["vocals":song.url] },preferred:.bs,render:{ _ in [:] },report:{ _ in })
    let result = await jobs.request(song,checkOnly:true)
    #expect(result.contains("available now") && result.contains("original"))
    #expect(!result.contains("requested") && !result.contains("Queued"))
  }

  private func install(_ song: Song, tone: Song) throws {
    let folder = try StemSet.directory(song.url).appendingPathComponent(StemSet.bs.key)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    for part in StemSet.bs.model.parts {
      try FileManager.default.copyItem(at:tone.url,to:folder.appendingPathComponent(part+".wav"))
    }
    try JSONEncoder().encode(StemSet.bs).write(to:folder.appendingPathComponent("set.json"))
  }

  @Test func discoverThenCompareAndSampleWithoutASeparationJob() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    var songs = try f.library()
    for id in ["a","b"] { songs[id]?.genre = "Deep house"; songs[id]?.key = "3A" }
    let a = try #require(songs["a"]), b = try #require(songs["b"])
    let first = try StemSet.directory(a.url), second = try StemSet.directory(b.url)
    defer {
      try? FileManager.default.removeItem(at:first)
      try? FileManager.default.removeItem(at:second)
    }
    try install(a,tone:songs["c"]!)
    try install(b,tone:songs["d"]!)
    let library = Catalog(Array(songs.values)), studio = PassageStudio()
    for song in songs.values { _ = try library.passageIndex.load(song,cache:nil,cachedOnly:true) }
    #expect(library.passageIndex.prepared.count == 2)
    func tool(_ name: String, _ args: Object, allowance: Int = 0,
              active: [String:Song] = [:]) async throws -> (String,AudioComparison.Passage?) {
      try await studio.perform(name,args:args,dj:DJTurn(messages:[],playing:true),library:library,active:active,
                               allowance:allowance,known:{ _ in false })
    }
    func page(_ extra: Object) async throws -> Object {
      var q: Object = ["stem":"piano","bpm":121,"bars":2,"genre":"HOUSE","key":"3a","limit":1]
      q.merge(extra,uniquingKeysWith:{ _,b in b })
      let (text,clip) = try await tool("layer_sources",q)
      #expect(clip == nil && !text.contains(f.root.path))
      return try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)
    }
    await #expect(throws:PlayerIssue.self) { try await page(["ids":["a"]]) }
    let p1 = try await page([:])
    #expect(p1["next_offset"] as? Int == 1 && p1["candidate_tracks"] as? Int == 2)
    #expect(studio.sources == ["a"])
    let p2 = try await page(["offset":1])
    #expect(p2["next_offset"] == nil && studio.sources == ["a","b"])
    let none = try await page(["key":"6B"])
    #expect(none["candidate_tracks"] as? Int == 0)
    let focused = try await page(["ids":["a"]])
    let phrases = try #require(focused["sources"] as? [Object])
    #expect(phrases.count == 3 && phrases.first?["stem_set"] as? String == StemSet.bs.key)
    let times = phrases.compactMap { $0["cue_seconds"] as? Double }
    try #require(times == [0,4,8])

    let choices: [Object] = [["id":"a","stem":"piano","start_seconds":0],
                             ["id":"b","stem":"drums","start_seconds":2]]
    var ask: Object = ["choices":choices,"seconds":1]
    let local = try await tool("compare_stems",ask)
    #expect(local.1 == nil && local.0.contains("isolation"))
    ask["listen"] = true
    await #expect(throws:PlayerIssue.self) { try await tool("compare_stems",ask,allowance:1) }
    var limited = b
    limited.mixIntent.protected = [2.5..<4]
    await #expect(throws:PlayerIssue.self) {
      try await tool("compare_stems",ask,allowance:2,active:["b":limited])
    }
    let result = try await tool("compare_stems",ask,allowance:2)
    let clip = try #require(result.1)
    #expect(clip.seconds == 2 && clip.trackIDs == ["a","b"])
    let encoded = try #require(clip.part["audio_url"] as? String)
    let raw = try #require(Data(base64Encoded:String(encoded.split(separator:",").last!)))
    let stream = raw.withUnsafeBytes { $0.bindMemory(to:Int16.self).map { Float($0)/32768 } }
    #expect(f.level(stream,at:0.2,hz:1200,sampleRate:stream.count/2) > 0.05)
    #expect(f.level(stream,at:1.2,hz:4000,sampleRate:stream.count/2) > 0.05)
    let cut: Object = ["name":"piano","id":"a","stem":"piano","stem_set":StemSet.bs.key,"start_seconds":times[0],"seconds":1]
    _ = try await tool("sample_bank",cut)
    #expect(studio.bank.saved.first?.stem_set == StemSet.bs.key)
    var beatCut = cut
    beatCut["seconds"] = nil
    beatCut["beats"] = 4
    let report = try await tool("sample_bank",beatCut)
    #expect(report.0.contains("isolation") && report.1 == nil)
    beatCut["slice_beats"] = 0.5
    _ = try await tool("sample_bank",beatCut)
    let slices = studio.bank.saved.suffix(8)
    #expect(slices.count == 8 && slices.allSatisfy { $0.stem_set == StemSet.bs.key && $0.sourceBeats == 0.5 })
    try FileManager.default.removeItem(at:first)
    let gone = try await page(["ids":["a"]])
    #expect((gone["sources"] as? [Object])?.isEmpty == true)
    #expect(library.passageIndex.prepared.count == 1)
  }

  @Test func invalidAndDuplicateCuesCannotBypassValidation() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let studio = PassageStudio(), library = Catalog([try f.tone("a",100)])
    let duplicate: Object = ["id":"a","start_seconds":1,"seconds":1,
      "choices":[["stem":"full"],["stem":"full","id":"a","start_seconds":1] as Object]]
    await #expect(throws:PlayerIssue.self) {
      try await studio.compareStems(duplicate,library:library,active:[:],allowance:0,known:{ _ in true })
    }
    for invalid: Object in [["stem":"vocals","limit":0],["stem":"piano","bars":3],
                            ["stem":"not_a_stem"],["stem":"drums","offset":-1],["stem":"bass","bpm":0]] {
      #expect(throws:PlayerIssue.self) { try StemSearch.parse(invalid,known:{ _ in true }) }
    }
  }
}
