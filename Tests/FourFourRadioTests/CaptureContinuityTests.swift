// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

struct CaptureContinuityTests {
  @Test func masterAndReviewRejectSeekButAllowExactBoundaries() throws {
    let source = RecentMix(), fx = RecentMixTests()
    let head = Playhead(song:Song(id:"a",title:"Test",url:fx.fx.root),bpm:120)
    let tone = try fx.tone(0.25)
    for _ in 0..<2 { source.append(tone,head:head) }
    source.interrupt()
    for _ in 0..<2 { source.append(tone,head:head) }
    #expect(throws:PlayerIssue.self) { try source.capture("Splice",at:1.5,beats:1) }
    #expect(throws:PlayerIssue.self) { try source.review(start:0.5,seconds:1) }
    _ = try source.review(start:1,seconds:1)
    _ = try source.capture("Before",at:1,beats:1)
    let after = try source.capture("After",at:2,beats:1)
    #expect(after.cut.info["capture_stage"] as? String == "master_post_limiter")
  }

  @Test func channelSumFollowsReleaseToLead() throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    let songs = try f.library()
    var parts = Array(f.parts.prefix(2))
    parts[1].lead_beat = nil
    parts[1].end = 6
    parts[1].shared = true
    parts[1].moves = [.init(beat:1,gain:0.45,echo:0.6)]
    let score = try DeckPassage.resolve("exit",.init(parts:parts),songs:songs)
    let run = try PassagePlayer(score)
    try run.endOnLead("exit",beat:3,length:2)
    let release = try #require(run.release)
    let pcm = try PerformanceWindow.buffer(frames:4096)
    var error: Float = 0, wet: Float = 0
    while run.frame < release.upperBound {
      let taps = run.makeCapture(capacity:4096,lanes:run.active)
      try run.render(pcm,capture:taps)
      let n = Int(pcm.frameLength)
      try #require(n > 0)
      for i in 0..<n {
        let sum = taps.read([1,2,6],at:i)
        let out = pcm.floatChannelData!
        error = max(error,abs(sum.x-out[0][i]),abs(sum.y-out[1][i]))
        wet = max(wet,abs(taps.read([6],at:i).x))
      }
      if run.frame == release.upperBound {
        #expect(taps.read([2],at:n-1) == .zero)
        #expect(taps.read([6],at:n-1) == .zero)
      }
    }
    #expect(error < 0.00001)
    #expect(wet > 0.001)
  }
}
