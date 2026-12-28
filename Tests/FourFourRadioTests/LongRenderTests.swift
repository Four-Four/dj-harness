// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

struct LongRenderTests {
  // The normal smoke test checks the same path. Use the release compiler
  // and DJ_LONG_RENDER=1 for two hours of output without driving speakers.
  @Test func sustainedPassageOutputWithRecentAudio() async throws {
    let full = ProcessInfo.processInfo.environment["DJ_LONG_RENDER"] == "1"
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    let songs = try f.library(), lib = Catalog(Array(songs.values))
    let lead = try #require(songs["a"])
    let studio = PassageStudio(), recent = studio.bank.recent, kit = GrooveboxTests()
    let pad = try await kit.instrument(studio,["name":"Test","lanes":[["name":"pulse","sound":"rim","grid":"X..."]]])
    var parts: [Object] = [["deck":1,"id":"a","start":0,"end":32,"cue_seconds":0,"lead_beat":0]]
    for (i,id) in ["b","c","d"].enumerated() {
      parts.append(["deck":i+2,"id":id,"start":0,"end":8,"cue_seconds":1,"loop_beats":4])
    }
    var layer = kit.pad(pad.cut.key)
    layer["end"] = 32
    layer["duck"] = ["source":1,"band":"full"] as Object
    parts.append(layer)
    let plan = try await studio.compose(["parts":parts],library:lib,active:[:],known:{ _ in true })
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let iterations = full ? 450 : 1
    var blocks = 0, maximum: Float = 0, samples = [Double]()
    let started = Date()
    for n in 0..<iterations {
      try autoreleasepool {
        let run = try PassagePlayer(plan)
        while run.frame < run.total {
          let pcm = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4096))
          let start = run.frame
          let taps = run.makeCapture(capacity:4096,lanes:run.active)
          try run.render(pcm,capture:taps)
          guard run.frame > start, let channels = pcm.floatChannelData else { throw PlayerIssue("No render progress.") }
          for c in 0...1 {
            for i in 0..<Int(pcm.frameLength) {
              let v = abs(channels[c][i])
              if !v.isFinite || v > 1 { throw PlayerIssue("Invalid output.") }
              maximum = max(maximum,v)
            }
          }
          var head = Playhead(song:lead,bpm:plan.bpm)
          head.decks = run.monitor(from:start,leader:0)
          recent.append(pcm,head:head,score:plan,capture:taps)
          blocks += 1
        }
        if n%25 == 0 || n == iterations-1 {
          let mark = try #require(recent.info?["end_beat"] as? Double)
          let clip = try recent.capture("Check",at:mark-4,beats:3,channels:[5])
          #expect(clip.peak > 0 && clip.frames.count == 72000)
          var info = mach_task_basic_info(), count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size/4)
          let rc = withUnsafeMutablePointer(to:&info) { ptr in
            ptr.withMemoryRebound(to:integer_t.self,capacity:Int(count)) {
              task_info(mach_task_self_,task_flavor_t(MACH_TASK_BASIC_INFO),$0,&count)
            }
          }
          if rc == KERN_SUCCESS { samples.append(Double(info.resident_size)/1e6) }
        }
      }
    }
    #expect(abs(recent.seconds-Double(iterations*16)) < 0.001 && maximum > 0)
    if full && samples.count >= 5 {
      #expect(samples.last! < samples[3]+64)
    }
    print("LONG RENDER · seconds \(recent.seconds) · blocks \(blocks) · peak \(maximum) · RSS MB \(samples.map { Int($0) }) · elapsed \(Date().timeIntervalSince(started))s")
  }
}
