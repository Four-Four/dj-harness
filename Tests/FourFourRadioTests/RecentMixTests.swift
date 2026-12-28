import AVFoundation
import Testing
@testable import FourFourRadio

struct RecentMixTests {
  let fx = PassageTests()

  func tone(_ level: Float) throws -> AVAudioPCMBuffer {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:24000))
    pcm.frameLength = 24000
    for i in 0..<24000 {
      pcm.floatChannelData![0][i] = level
      pcm.floatChannelData![1][i] = -level
    }
    return pcm
  }

  @Test func retrospectiveCaptureTracksTempoChangesAndExcludesExpiredOrFutureBeats() throws {
    let source = RecentMix()
    let song = Song(id:"a",title:"Test",url:fx.root)
    let head = Playhead(song:song,bpm:120), slow = Playhead(song:song,bpm:60)
    let normal = try tone(0.25), quiet = try tone(0.1)
    for _ in 0..<129 { source.append(normal,head:head) }
    source.append(quiet,head:slow)
    #expect(source.info?["oldest_beat"] as? Double == 1.5)
    #expect(source.info?["end_beat"] as? Double == 129.5)
    #expect(throws:PlayerIssue.self) { try source.capture("Expired",at:1,beats:1) }
    #expect(throws:PlayerIssue.self) { try source.capture("Future",at:129,beats:1) }
    #expect(throws:PlayerIssue.self) { try source.capture("Too long",at:15,beats:17) }
    let mix = try source.capture("Overlap",at:128.5,beats:1)
    #expect(mix.frames.count == 36000)
    #expect(mix.frames[11999] == SIMD2<Float>(0.25,-0.25))
    #expect(mix.frames[12000] == SIMD2<Float>(0.1,-0.1))
    var reserved = head
    reserved.song?.mixIntent.protected = [0..<5]
    source.append(normal,head:reserved)
    #expect(throws:PlayerIssue.self) { try source.capture("Protected",at:129.5,beats:1) }
    source.clear()
    #expect(source.info == nil)
    #expect(throws:PlayerIssue.self) { try source.capture("No longer here",at:129,beats:0.5) }
  }

  @Test @MainActor func onlyPresentedAudioCanBeCutAndReplayed() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library(), catalog = Catalog(Array(songs.values))
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    let bank = RadioSampleBank(), studio = PassageStudio(bank:bank)
    output.setRecentMix(bank.recent)
    output.setMixPoints(true)
    output.enqueue([songs["a"]!],replace:true,start:false)
    try await Task.sleep(for:.milliseconds(100))
    #expect(bank.recent.info == nil)
    output.setPlaying(true)
    try await fx.waitFor { (bank.recent.info?["end_beat"] as? Double ?? 0) >= 2 }
    let result = try await studio.samples(["name":"Master","master_beat":0,"beats":1],library:catalog,
      active:[:],allowance:0,known:{_ in false})
    #expect(result.1 == nil && result.0.contains("temporary"))
    let sample = try #require(bank.masterCuts.first)
    #expect(try sample.measureGroove(bpm:nil).span == 1)
    let actual = hardware.blocks.flatMap { fx.values($0.1) }
    #expect(sample.frames.count == 24000 && sample.frames.map(\.x).elementsEqual(actual.prefix(24000)))
    let next = PassageStudio(bank:bank), helper = SamplerTests()
    let parts = [helper.root,helper.layer(sample.cut.key)]
    let score = try await next.compose(["parts":parts,"save_as":"Memory"],library:catalog,active:[:],known:{$0=="a"})
    #expect(score.clips.last?.song.title == "Master mix" && score.order == ["a"])
    #expect(bank.persistentPhrases.isEmpty && bank.saved.isEmpty && bank.phrases.count == 1)
    let restored = try await PassageStudio(bank:bank).compose(["recall":"Memory"],library:catalog,active:[:],known:{ _ in true })
    #expect(restored.clips.last?.sample?.frames.count == 24000)
    let dry = try await next.compose(["parts":[helper.root]],library:catalog,active:[:],known:{_ in true})
    let a = fx.values(try PassagePlayer.excerpt(score,beat:0,seconds:2))
    let b = fx.values(try PassagePlayer.excerpt(dry,beat:0,seconds:2))
    #expect(!a.elementsEqual(b))
    for _ in 0..<8 { bank.storeMaster(try bank.recent.capture("New",at:0,beats:1)) }
    #expect(bank.masterCuts.count == 8 && bank.phrases.isEmpty)
    output.setMixPoints(false)
    try await fx.waitFor { bank.recent.info == nil }
  }
}
