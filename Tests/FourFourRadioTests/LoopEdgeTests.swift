// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

struct LoopEdgeTests {
  let f = PassageTests()

  @Test func closeOnlyTheTailAndPreserveContinuousAudio() {
    var silence = [SIMD2<Float>]()
    LoopEdge.close(&silence)
    #expect(silence.isEmpty)
    let wave = (0..<4800).map { i -> SIMD2<Float> in
      let x = Float(sin(12*Double.pi*Double(i)/4800))
      return SIMD2(x,-0.3*x)
    }
    var loop = wave
    LoopEdge.close(&loop)
    #expect(loop == wave)
    loop[0] = SIMD2(-0.6,0.2)
    let original = loop
    LoopEdge.close(&loop)
    #expect(loop[0] == original[0] && loop.last == loop.first)
    #expect(loop.dropLast(96).elementsEqual(original.dropLast(96)))
    let slope = zip(loop.suffix(96),loop.suffix(95)).map { abs($1.x-$0.x) }
    #expect((slope.max() ?? 0) < 0.04)
  }

  @Test func fractionalCueNeverBorrowsFromTheNeighbouringBeat() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let song = try f.tone("fraction",1000)
    let pages = try StereoPages(PCMReader(song.url))
    let first = try pages.source(at:5)
    let last = try pages.source(at:22)
    pages.confineLoop(from:4.5/48000,duration:18.5/48000)
    #expect(try pages.source(at:4) == .zero)
    #expect(try pages.source(at:4.5) == first)
    #expect(try pages.source(at:22.8) == last)
    #expect(try pages.source(at:23) == .zero)
  }

  // The chosen second begins with a one millisecond pulse. Immediately
  // after the loop comes another sound that must never appear in the loop.
  @Test func keepTheFirstAttackAndExcludeTheFollowingSound() throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    let lead = try f.tone("lead",220)
    let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let frame = try #require(AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:48000))
    frame.frameLength = 48000
    let channel = try #require(frame.floatChannelData)
    func render(_ next: Float) throws -> [Float] {
      let url = f.root.appendingPathComponent(next == 0 ? "quiet.caf" : "loud.caf")
      do {
        let file = try AVAudioFile(forWriting:url,settings:fmt.settings)
        for second in 0..<4 {
          for i in 0..<48000 {
            let sample: Float = second == 1 && (8..<56).contains(i) ? 0.4 : second == 2 ? next : 0
            channel[0][i] = sample
            channel[1][i] = -sample
          }
          try file.write(from:frame)
        }
      }
      var layer = Song(id:"b",title:"b",bpm:120,duration:4,url:url)
      layer.mixIntent.protected = [2..<3]
      let parts = [PassageDraft.Part(deck:1,id:"lead",start:0,end:8,cue_seconds:0,lead_beat:0),
                   PassageDraft.Part(deck:2,id:"b",start:0,end:8,cue_seconds:1,loop_beats:2,sync:false,
                                     moves:[.init(beat:0,gain:1)])]
      let score = try DeckPassage.resolve("pulse",.init(parts:parts),songs:["lead":lead,"b":layer])
      return f.values(try PassagePlayer.excerpt(score,beat:0,seconds:3,monitor:.init(parts:[2],solo:true)))
    }
    let quiet = try render(0), loud = try render(-0.5)
    let error = zip(quiet,loud).reduce(Float.zero) { max($0,abs($1.0-$1.1)) }
    #expect(error < 0.000001)
    #expect(abs(quiet[48016]-0.28) < 0.0001)
    #expect(abs(quiet[96016]-0.28) < 0.0001)
  }
}
