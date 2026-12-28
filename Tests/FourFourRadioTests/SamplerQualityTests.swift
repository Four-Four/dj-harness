import AVFoundation
import Testing
@testable import FourFourRadio

struct SamplerQualityTests {
  private let fx = PassageTests()
  private let layer = GrooveboxTests()
  private func decode(_ text: String) throws -> Object {
    try #require(try JSONSerialization.jsonObject(with:Data(text.utf8)) as? Object)
  }

  @Test func fourSemitonesChangeTheTimingOfAnExposedPhrase() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let song = try fx.tone("one",440)
    let cut = try RadioSample.read(song,name:"test",stem:"vocals",start:0,seconds:2.182,stems:{_ in ["vocals":song.url]})
    let studio = PassageStudio(), catalog = Catalog([song])
    studio.pads[cut.cut.key] = cut
    let hit = SamplePattern.Hit(beat:0,pitch:4)
    let (printed,assessment) = try cut.audition(hit,root:nil,bpm:122)
    #expect(assessment.warning != nil && abs(assessment.change-0.25992) < 0.0001)
    #expect(abs(printed.duration-1.732) < 0.001)
    let sequence = try SampleSequence(cut,pattern:.init(key:cut.cut.key,hits:[hit]),start:0,end:8,beat:60.0/122)
    #expect(printed.frames.indices.allSatisfy { printed.frames[$0] == sequence.sample($0) })
    let request: Object = ["check_key":cut.cut.key,"hit":["beat":0,"pitch":4],"bpm":122]
    let checked = try await studio.samples(request,library:catalog,active:[:],allowance:0,known:{_ in false})
    #expect(checked.1 == nil && checked.0.contains("Large vocal shift"))
    let preview: Object = ["hear_key":cut.cut.key,"bpm":122,"hit":["beat":0,"pitch":4,"keep_duration":true] as Object]
    let heard = try await studio.samples(preview,library:catalog,active:[:],allowance:3,known:{_ in true})
    #expect(heard.1?.seconds == 3 && heard.1?.label.contains("pitch lock") == true)
    let change = try #require(try decode(heard.0)["hit"] as? Object)
    #expect(change["speed_change_pct"] as? Double == 0)
    await #expect(throws:PlayerIssue.self) {
      try await studio.samples(preview,library:catalog,active:[:],allowance:2,known:{_ in true})
    }
    #expect(studio.pads[cut.cut.key]?.frames.count == cut.frames.count)
  }

  @Test func patternReportsHiddenTranspositionAndLeavesShortHitsAlone() throws {
    let vocal = RadioSampleBank.Cut(key:"v",name:"Voice",id:"a",stem:"vocals",start_seconds:2,seconds:4.364,
      modified:nil,size:nil,title:"A",artist:"A")
    let lane = DrumLoop.Lane(name:"answer",sound:"v",hits:[.init(beat:0,note:"E4",preserve_formants:true)],root:"C4")
    var loop = DrumLoop(beats:8,bpm:122,swing:0,lanes:[lane],sources:[vocal])
    let check = try #require(loop.concerns.first)
    #expect(check["lane"] as? String == "answer" && check["semitones"] as? Int == 4)
    loop.lanes[0].hits = [.init(beat:0,pitch:1,keep_duration:true)]
    #expect(loop.concerns.isEmpty)
    loop.lanes[0].hits = [.init(beat:0,pitch:-12)]
    #expect(!loop.concerns.isEmpty)
    loop.lanes[0].gain = 0
    #expect(loop.concerns.isEmpty)
    let drum = RadioSampleBank.Cut(key:"d",name:"hit",id:"a",stem:"drums",start_seconds:2,seconds:0.12,
      modified:nil,size:nil,title:"A",artist:"A")
    let rhythm = SamplePattern(key:"d",hits:[.init(beat:0,pitch:7)])
    #expect(rhythm.concern(drum,bpm:130) == nil)
  }

  @Test func soloMuteAndReplaceOneOfTwoPadsWithoutChangingOriginal() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library(), library = Catalog(Array(songs.values)), studio = PassageStudio()
    let turn = DJTurn(messages:[],playing:true)
    let a = try RadioSample.read(songs["b"]!,name:"first",stem:nil,start:0,seconds:4)
    let b = try RadioSample.read(songs["c"]!,name:"second",stem:nil,start:0,seconds:4)
    studio.pads[a.cut.key] = a
    studio.pads[b.cut.key] = b
    func pad(_ cut:RadioSample) -> Object {
      var row = layer.pad(cut.cut.key)
      row["moves"] = [["beat":0,"gain":1]]
      return row
    }
    let score = try await studio.compose(["parts":[layer.root,pad(a),pad(b)]],library:library,active:[:],known:{_ in true})
    #expect(score.layerChecks.first?["possible_musical_parts"] as? [Int] == [1,2,3])
    let solo = try PartMonitor.read(["solo_parts":[2]],count:3)
    let mute = try PartMonitor.read(["mute_parts":[2]],count:3)
    let isolated = fx.values(try PassagePlayer.excerpt(score,beat:2,seconds:1,monitor:solo))
    let bed = fx.values(try PassagePlayer.excerpt(score,beat:2,seconds:1,monitor:mute))
    #expect(fx.level(isolated,at:0.2,hz:700) > 0.08 && fx.level(isolated,at:0.2,hz:1200) < 0.001)
    #expect(fx.level(bed,at:0.2,hz:700) < 0.001 && fx.level(bed,at:0.2,hz:1200) > 0.08)
    let args: Object = ["passage":score.name,"beat":2,"seconds":1]
    let result = try await studio.perform("check_handoff",args:args,dj:turn,library:library,active:[:],allowance:0,known:{_ in true})
    let report = try #require(try decode(result.0)["midrange"] as? Object)
    #expect(result.1 == nil && report["parts"] as? [Int] == [1,2,3])
    var play = args
    play["solo_parts"] = [3]
    let listen = try await studio.perform("rehearse_passage",args:play,dj:turn,library:library,active:[:],allowance:1,known:{_ in true})
    #expect(listen.1?.label.contains("solo_parts [3]") == true)
    #expect(listen.1?.trackIDs == ["c"])
    let thinner = try await studio.compose(["based_on":score.name,"remove_parts":[2]],library:library,active:[:],known:{_ in true})
    #expect(thinner.clips.count == 2 && thinner.clips[1].sample?.cut.key == b.cut.key)
    #expect(thinner.layerChecks.isEmpty)
    let swapped = try await studio.compose(["based_on":score.name,"replace_part":2,"parts":[pad(b)]],library:library,active:[:],known:{_ in true})
    #expect(swapped.clips.count == 3 && swapped.clips[1].sample?.cut.key == b.cut.key)
    #expect(swapped.clips[2].part == score.clips[2].part)
    #expect(score.clips[1].sample?.cut.key == a.cut.key)
    await #expect(throws:PlayerIssue.self) {
      try await studio.compose(["based_on":score.name,"remove_parts":[1]],library:library,active:[:],known:{_ in true})
    }
  }

  @Test func invalidMonitorDoesNotSendAnUnfilteredClip() {
    for item: Object in [["solo_parts":[0]],["mute_parts":[1,2]],["solo_parts":[3]],["solo_parts":[1,1]],
                         ["solo_parts":[1],"mute_parts":[2]],["mute_parts":[true]],["mute_parts":[]]] {
      #expect(throws:PlayerIssue.self) { try PartMonitor.read(item,count:2) }
    }
  }

  @Test func melodicStemKeepsItsToneAcrossGridBeats() throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let lead = try fx.tone("a",120), melody = try fx.tone("b",633,bpm:124)
    let primary = PassageDraft.Part(deck:1,id:"a",start:0,end:10,cue_seconds:1,lead_beat:0)
    let layer = PassageDraft.Part(deck:2,id:"b",start:0,end:10,cue_seconds:2,stem:"instruments",
                                  moves:[.init(beat:0,gain:1)])
    let score = try DeckPassage.resolve("test",.init(parts:[primary,layer]),songs:["a":lead,"b":melody],
                                        stems:{_ in ["instruments":melody.url]})
    #expect(score.tuningChecks.first?["part"] as? Int == 2)
    let solo = try PartMonitor.read(["solo_parts":[2]],count:2)
    let actual = fx.values(try PassagePlayer.excerpt(score,beat:0,seconds:4,monitor:solo))
    // Reproduce grid-forced splices on a sustained, non-percussive signal.
    let forced = try MixDeck(melody)
    try forced.seek(score.clips[1].cue)
    forced.speed = score.clips[1].rate
    forced.beatLock = BeatLock(first:0,period:score.beat*48000)
    var baseline = [Float]()
    for _ in 0..<actual.count { baseline.append(try forced.sample().0 * 0.7) }
    func dips(_ samples: [Float]) -> Float {
      stride(from:4800,to:samples.count-240,by:120).map { i in
        sqrt(samples[i..<(i+240)].reduce(Float.zero) { $0+$1*$1 }/240)
      }.min() ?? 0
    }
    let old = dips(baseline), new = dips(actual)
    print("633 Hz stem at 124 to 120 BPM, minimum 5 ms RMS with forced splices \(old), rendered \(new)")
    #expect(new > 0.08 && new > old*1.1)
    #expect(fx.level(actual,at:1.2,hz:633) > 0.11)
  }

  @Test func onlyIdentifyKnownStemSources() {
    func method(_ path: String) -> String? { RadioStems.method(["vocals":URL(fileURLWithPath:path)]) }
    #expect(method("/stems/vocals.caf") == "Unknown")
    #expect(method("/stems/hpss-v5-four-stem/abc/vocals.caf") == "HPSS")
    #expect(method("/stems/demucs-mlx-example/abc/vocals.caf") == "Demucs")
    #expect(method("/DJ Harness/Stems/abc/vocals.caf") == "Demucs")
    #expect(method("/track.stems/vocals.wav") == "Sidecar")
  }

  @Test func stemLevelAndLengthChecks() throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let song = try fx.tone("v",440)
    #expect(throws:PlayerIssue.self) { try RadioSample.checkAlignment(22.1,with:song.url) }
    try RadioSample.checkAlignment(22.001,with:song.url)
    let source = try RadioSample.read(song,name:"Full",stem:nil,start:0,seconds:0.5)
    let quiet = RadioSample(cut:source.cut,frames:source.frames.map { $0*0.02 },peak:0.004,duration:0.5)
    let result = quiet.isolationReport(against:source)
    #expect((result["db_relative_to_mix"] as? Double ?? 0) < -33 && result["check"] != nil)
    #expect(source.isolationReport(against:source)["check"] == nil)
  }
}
