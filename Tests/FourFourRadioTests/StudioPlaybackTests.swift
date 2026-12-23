import AVFoundation
import Testing
@testable import FourFourRadio

struct StudioPlaybackTests {
  let fx = PassageTests()
  typealias Part = PassageDraft.Part
  typealias Move = PassageDraft.Move

  @Test @MainActor func fourRecordsAndFourPadsReachTheDeviceTogether() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library()
    var parts = fx.parts
    parts[1].duck = Duck(source:5,band:"full",depth_db:4)
    parts[2].shared = true
    parts[2].moves = [Move(beat:3,echo:0.1,reverb:0.2),Move(beat:5,echo:0,reverb:0)]
    let sample = try RadioSample.read(songs["b"]!,name:"Bell",stem:nil,start:0,seconds:0.35)
    for note in ["C4","Eb4","G4","Bb4"] {
      let pattern = SamplePattern(key:sample.cut.key,hits:[.init(beat:0,note:note)],repeat_beats:1,root:"C4")
      parts.append(Part(deck:5,id:"b",start:3,end:6,cue_seconds:0,
        moves:[Move(beat:3,gain:0.12,echo:0.5,reverb:0.2)],sampler:pattern,shared:true))
    }
    let bus = SharedFX(echo_beats:0.5,feedback:0.8,moves:[.init(beat:6,feedback:0.6,feedback_filter:0.3)])
    let score = try DeckPassage.resolve("voices",.init(parts:parts,bus:bus),songs:songs,samples:[sample.cut.key:sample])
    #expect(throws:PlayerIssue.self) { try PassageDraft(parts:parts+[parts.last!]).validate() }
    let rehearsal = try PassagePlayer.excerpt(score,beat:0,seconds:5)
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var seen = false, finished = false
    output.onPerformance = { if $0.hasPrefix("Completed voices") { finished = true } }
    output.onChange = { state in
      guard let monitor = state.head.decks, monitor.count == 5,
            monitor.channels.first(where:{ $0.id == 2 })?.reduction ?? 0 > 1,
            monitor.busPeak > 0.0001 else { return }
      let chord = monitor.allParts.filter { $0.id == 5 }.compactMap { $0.sample?.pitch }.sorted()
      if chord == [0,3,7,10] { seen = true }
    }
    output.setMixPoints(true)
    output.enqueue(score.order.map { songs[$0]! },replace:true,start:false,passages:[try PassagePlayer(score)])
    output.setPlaying(true)
    try await fx.waitFor { finished }
    #expect(seen)
    for ch in 0..<2 {
      let recorded = hardware.blocks.flatMap { block in
        Array(UnsafeBufferPointer(start:block.1.floatChannelData![ch],count:Int(block.1.frameLength)))
      }
      try #require(recorded.count >= 288000)
      let expected = UnsafeBufferPointer(start:rehearsal.floatChannelData![ch],count:240000)
      let peakError = zip(recorded[48000..<288000],expected).map { abs($0-$1) }.max()!
      #expect(peakError < 0.00001)
    }
  }

  @Test func sharedTailSurvivesPartExitAndAcceptsALiveEdit() throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library()
    let pieces = [
      Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0),
      Part(deck:2,id:"b",start:0,end:1,cue_seconds:2,moves:[Move(beat:0,gain:0.8,echo:1)],shared:true),
      Part(deck:3,id:"d",start:1,end:2,cue_seconds:2,moves:[Move(beat:1,gain:0.8,echo:1)],shared:true)
    ]
    let config = SharedFX(echo_beats:1,feedback:0.85)
    let score = try DeckPassage.resolve("shared",.init(parts:pieces,bus:config),songs:songs)
    let first = fx.values(try PassagePlayer.excerpt(score,beat:0,seconds:4))
    #expect(fx.level(first,at:1.1,hz:700) > 0.03 && fx.level(first,at:1.1,hz:4000) > 0.03)
    let late = fx.values(try PassagePlayer.excerpt(score,beat:2,seconds:2))
    #expect(first[48000..<144000].elementsEqual(late))
    let run = try PassagePlayer(score)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let scratch = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:24000))
    var actual = [Float]()
    for i in 0..<8 {
      if i == 2 {
        #expect(throws:PlayerIssue.self) { try run.shape(.init(passage:"other",feedback:0)) }
        #expect(throws:PlayerIssue.self) { try run.shape(.init(passage:"shared",part:2,feedback:0)) }
        #expect(throws:PlayerIssue.self) { try run.shape(.init(passage:"shared",feedback:1)) }
        #expect(throws:PlayerIssue.self) { try run.shape(.init(passage:"shared",feedback:0,beats:8)) }
        #expect(try run.shape(.init(passage:"shared",feedback:0,feedback_filter:0.9,beats:0.25)) == 2)
      }
      try run.render(scratch)
      actual += fx.values(scratch)
    }
    #expect(first.prefix(72000).elementsEqual(actual.prefix(72000)))
    #expect(fx.level(actual,at:1.8,hz:4000) < 0.00001 && fx.level(first,at:1.8,hz:4000) > 0.02)
    #expect(actual.allSatisfy { $0.isFinite && abs($0) < 1 })
  }

  @Test func phraseCanBeRehearsedAfterRelaunchAgainstANewLead() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library(), lib = Catalog(Array(songs.values))
    let previous = PassageStudio(), helpers = SamplerTests()
    _ = try await previous.samples(helpers.capture,library:lib,active:[:],allowance:0,known:{ _ in true })
    let key = try #require(previous.bank.saved.first?.key)
    let measured = try await previous.samples(["groove_key":key,"bpm":120],library:lib,active:[:],allowance:0,known:{_ in false})
    #expect(measured.1 == nil && measured.0.contains("hits"))
    var layer = helpers.layer(key)
    layer["shared"] = true
    layer["duck"] = ["source":1]
    let bus: Object = ["echo_beats":0.75,"moves":[["beat":2,"feedback":0.9,"feedback_filter":-0.5]]]
    let score = try await previous.compose(["parts":[helpers.root,layer],"bus":bus,"save_as":"Bell"],library:lib,active:[:],known:{_ in true})
    let saved = try JSONEncoder().encode(previous.bank.phrases)
    #expect(!String(decoding:saved,as:UTF8.self).contains(fx.root.lastPathComponent))
    let bank = RadioSampleBank(phrases:try JSONDecoder().decode([RadioSampleBank.Phrase].self,from:saved))
    let next = PassageStudio(bank:bank)
    let restored = try await next.compose(["recall":"Bell"],library:lib,active:[:],known:{_ in false})
    #expect(score.draft.parts == restored.draft.parts && score.draft.bus == restored.draft.bus)
    let a = fx.values(try PassagePlayer.excerpt(score,beat:0,seconds:2))
    let b = fx.values(try PassagePlayer.excerpt(restored,beat:0,seconds:2))
    #expect(a.elementsEqual(b))
    var root = helpers.root
    root["id"] = "c"
    let changed = try await next.compose(["recall":"Bell","parts":[root]],library:lib,active:[:],known:{$0=="c"})
    #expect(changed.order == ["c"] && changed.draft.parts[0] == score.draft.parts[1])
    #expect(bank.phrases.first?.draft.parts.first?.id == "a")
    await #expect(throws:PlayerIssue.self) {
      try await next.compose(["recall":"Gone"],library:lib,active:[:],known:{_ in true})
    }
  }
}
