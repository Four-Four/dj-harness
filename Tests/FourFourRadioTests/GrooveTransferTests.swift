// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

struct GrooveTransferTests {
  typealias Stereo = SIMD2<Float>
  let f = PassageTests()
  let kit = GrooveboxTests()

  // Stereo test bursts, with a quiet pickup and a deliberately late attack.
  func fixture(_ studio: PassageStudio) -> RadioSample {
    var x = Array(repeating:Stereo.zero,count:96000)
    for (frame,hz,amplitude) in [(0,90.0,0.85),(6912,6500,0.24),(24000,90,0.38),(31200,6500,0.8),
                                 (48000,90,0.7),(54000,6500,0.55),(71904,90,0.52),(78912,6500,0.42)] {
      for i in 0..<2304 {
        let envelope = min(1,Double(i)/60)*exp(-Double(i)/640)
        let value = Float(amplitude*envelope*sin(2*Double.pi*hz*Double(i)/48000))
        x[frame+i] = Stereo(value,-value)
      }
    }
    let cut = RadioSampleBank.Cut(key:"test-pad",name:"Source",id:"source",stem:"drums",start_seconds:0,
      seconds:2,modified:nil,size:nil,title:"Test input",artist:"Fixture",sourceBeats:4)
    let pad = RadioSample(cut:cut,frames:x,peak:0.85,duration:2)
    studio.pads[cut.key] = pad
    return pad
  }

  @Test func savedRhythmSurvivesMasterExpiryAndNeedsNoAudio() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let lib = Catalog([],memoryURL:f.root.appendingPathComponent("test.db"))
    let studio = PassageStudio()
    var donor = fixture(studio)
    donor.cut.masterIDs = ["source"]
    studio.pads[donor.cut.key] = donor
    let args: Object = ["action":"save","key":donor.cut.key,"name":"Pickup","groove_only":true,"band":"high"]
    let saved = try await studio.repertoire(args,library:lib,active:[:],takes:[:],nextID:"").0
    let item = try #require(saved["item"] as? String)
    let repo = try Repertoire(lib)
    let files = try FileManager.default.contentsOfDirectory(atPath:repo.folder.path)
    #expect(files == [item+".plist"])
    let entry = try repo.read(item)
    #expect(entry.cuts.isEmpty && entry.files.isEmpty && entry.credits.isEmpty)
    #expect(entry.groove?.count == 4 && entry.grooveBand == .high)
    let later = PassageStudio()
    let lane: Object = ["name":"top","sound":"rim","groove":["item":item]]
    let pad = try await kit.instrument(later,["name":"New","beats":4,"lanes":[lane]],lib)
    #expect(pad.cut.loop?.lanes.first?.hits == entry.groove)
    let data = try JSONEncoder().encode(later.bank.saved)
    let bank = RadioSampleBank(try JSONDecoder().decode([RadioSampleBank.Cut].self,from:data))
    let reopened = PassageStudio(bank:bank)
    let restored = try await reopened.pad(pad.cut.key,library:Catalog([]),active:[:])
    #expect(restored.frames == pad.frames)
    let swap: Object = ["based_on":pad.cut.key,"lanes":[["name":"top","sound":"hat"]]]
    let changed = try await kit.instrument(reopened,swap)
    #expect(changed.cut.loop?.lanes.first?.hits == entry.groove)
    #expect(changed.frames != restored.frames)
    let sequence = try SampleSequence(changed,pattern:.init(key:changed.cut.key),start:0,end:4,beat:0.5)
    _ = sequence.sample(1000)
    let shown = sequence.display(from:0,through:1001)
    #expect(shown.instrument == "Groove" && shown.grooveLabel == "top · high rhythm from Pickup")
  }

  @Test func previewIsOptionalAndCanReturnOnlyCounts() async throws {
    let studio = PassageStudio(), source = fixture(studio)
    func preview(_ compact: Bool) async throws -> Object {
      let request: Object = ["groove_key":source.cut.key,"band":"high","min_velocity":0.9,"summary_only":compact]
      let (json,audio) = try await studio.samples(request,library:Catalog([]),active:[:],allowance:0,known:{ _ in false })
      #expect(audio == nil)
      return try #require(JSONSerialization.jsonObject(with:Data(json.utf8)) as? Object)
    }
    let short = try await preview(true)
    #expect(short["detected"] as? Int == 4 && short["hit_count"] as? Int == 1)
    #expect(short["span_beats"] as? Double == 4 && short["hits"] == nil)
    let all = try await preview(false)
    #expect((all["hits"] as? [Object])?.count == 1)
    #expect(try source.measureGroove(bpm:120.01).span == 4)
    var seconds = source
    seconds.cut.sourceBeats = nil
    #expect(throws:PlayerIssue.self) { try seconds.measureGroove(bpm:nil) }
    #expect(try seconds.measureGroove(bpm:90).span == 3)
  }

  @Test func invalidOrProtectedOriginsDoNotSavePartialPatterns() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let studio = PassageStudio(), key = fixture(studio).cut.key
    var protected = try f.tone("source",220)
    protected.mixIntent.protected = [0..<1]
    let invalid: [Object] = [["key":key,"item":"x"],["key":key,"band":"other"],["key":key,"gate":0],
      ["key":key,"min_velocity":2],["key":key,"unknown":1],["item":"x"],["key":"missing"]]
    var lanes: [Object] = invalid.map { ["name":"top","sound":"hat","groove":$0] }
    lanes.append(["name":"top","sound":"hat","groove":["key":key],"grid":"x..."])
    lanes.append(["name":"top","sound":"hat","groove":["key":key],"repeat_beats":1])
    let good: Object = ["name":"base","sound":"kick","groove":["key":key]]
    for lane in lanes {
      await #expect(throws:PlayerIssue.self) {
        try await studio.groovebox(["name":"test","beats":4,"lanes":[good,lane]],library:Catalog([]),active:[:])
      }
    }
    await #expect(throws:PlayerIssue.self) {
      try await studio.groovebox(["name":"test","beats":4,"lanes":[good]],library:Catalog([protected]),active:[:])
    }
    #expect(studio.bank.saved.isEmpty)
  }

  @Test func existingGrooveCanPlayAnotherRecordAndKeepItsCueLimits() async throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let studio = PassageStudio(), source = fixture(studio)
    var destination = try f.tone("destination",330)
    let song = try RadioSample.read(destination,name:"Tone",stem:nil,start:0,seconds:0.08)
    let lib = Catalog([destination],memoryURL:f.root.appendingPathComponent("library.db"))
    let repo = try Repertoire(lib)
    let hits = try source.measureGroove(bpm:120,band:.high).hits
    let old = Repertoire.Entry(name:"Old",notes:"",feedback:"",adapt:"",cuts:[source.cut],groove:hits,
                               bpm:120,files:[:],credits:[:])
    try repo.store(old)
    let later = PassageStudio()
    later.pads[song.cut.key] = song
    let lane: Object = ["name":"notes","sound":song.cut.key,"groove":["item":old.id.uuidString]]
    let pad = try await kit.instrument(later,["name":"Tone","beats":4,"lanes":[lane]],lib)
    #expect(pad.cut.trackIDs == ["destination"])
    #expect(pad.cut.loop?.lanes.first?.hits == hits)
    #expect(pad.cut.loop?.lanes.first?.repeat_beats == 4)
    #expect(pad.frames.prefix(6400).allSatisfy { $0 == .zero } && pad.peak > 0)
    destination.mixIntent.protected = [0..<1]
    await #expect(throws:PlayerIssue.self) {
      try await later.pad(pad.cut.key,library:lib,active:[destination.id:destination])
    }
  }

  @Test func densePhraseRetainsTheStrongFinalAccent() throws {
    let cut = RadioSampleBank.Cut(key:"dense",name:"Dense",id:"source",stem:nil,start_seconds:0,
      seconds:4,modified:nil,size:nil,title:"Test input",artist:"Fixture")
    var audio = Array(repeating:Stereo.zero,count:192000)
    for n in 0..<80 { audio[2400*n] = .init(repeating:n == 79 ? 1 : 0.3) }
    let dense = RadioSample(cut:cut,frames:audio,peak:1,duration:4)
    let result = try dense.measureGroove(bpm:120)
    #expect(result.detected == 80 && result.hits.count == 64)
    #expect(result.hits.last?.beat == 7.9 && result.hits.last?.velocity == 1)
  }

  @Test func oneRequestTransfersTimingAndAccentsWithoutCopyingTheSource() async throws {
    let studio = PassageStudio(), source = fixture(studio)
    let lanes: [Object] = [
      ["name":"bottom","sound":"kick","groove":["key":source.cut.key,"band":"low"]],
      ["name":"top","sound":"hat","groove":["key":source.cut.key,"band":"high","gate":0.125] as Object]]
    let pad = try await kit.instrument(studio,["name":"Transfer","beats":8,"bpm":100,"swing":1,"lanes":lanes])
    let loop = try #require(pad.cut.loop)
    let low = try #require(loop.lanes[0].hits)
    let high = try #require(loop.lanes[1].hits)
    try #require(low.count == 4 && high.count == 4)
    #expect(loop.sources.isEmpty && pad.cut.trackIDs.isEmpty)
    #expect(low[0].velocity! > low[1].velocity! && high[1].velocity! > high[0].velocity!)
    #expect(high.allSatisfy { $0.gate == 0.125 })
    let attacks = try #require(pad.rhythm?.attacks)
    try #require(attacks.count == 16)
    let expected = [0,6912,24000,31200,48000,54000,71904,78912]
    for i in expected.indices {
      #expect(abs(attacks[i]-Int((Double(expected[i])*1.2).rounded())) <= 116)
      #expect(attacks[i+8]-attacks[i] == 115200)
    }
  }
}
