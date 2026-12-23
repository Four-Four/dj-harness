import AVFoundation

extension Diagnostics {
  // Put the decks in opposite channels to measure their contributions to the actual PCM mix.
  static func checkBassHandover(grid: URL?, root: URL) throws {
    let rate = Int(MixDeck.hz)
    let format = AVAudioFormat(standardFormatWithSampleRate: MixDeck.hz, channels: 2)!
    func tone(_ channel: Int) throws -> Song {
      let url = root.appendingPathComponent("bass-\(channel).caf")
      var settings = format.settings
      settings[AVLinearPCMIsNonInterleaved] = false
      let file = try AVAudioFile(forWriting: url, settings: settings)
      let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(rate))!
      block.frameLength = block.frameCapacity
      for i in 0..<rate {
        let t = 2 * Double.pi * Double(i) / Double(rate)
        block.floatChannelData![channel][i] = Float(0.18 * (sin(60 * t) + sin(120 * t) + sin(2000 * t)))
        block.floatChannelData![1 - channel][i] = 0
      }
      for _ in 0..<10 { try file.write(from: block) }
      return Song(
        id: String(channel), title: "Tone", bpm: 120, duration: 10, url: url, analysis: grid)
    }
    let outgoing = try tone(0)
    let incoming = try tone(1)
    for short in [false, true] {
      let bus = MixBus()
      let out = try MixDeck(outgoing)
      if short { try out.seek(8.5) }
      bus.current = out
      bus.queued = try MixDeck(incoming)
      try bus.begin()
      guard let plan = bus.plan else { throw PlayerIssue("Bass test needs a handover") }
      try require(plan.matched != short, "cover both beat and short blends")
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
      var channels = [[Float](), [Float]()]
      while channels[0].count < Int((plan.delay + plan.seconds + 0.15) * Double(rate)) {
        try bus.render(into: buffer)
        try require(buffer.frameLength > 0, "no gap in bass handover")
        for ch in 0..<2 {
          channels[ch].append(
            contentsOf: UnsafeBufferPointer(
              start: buffer.floatChannelData![ch], count: Int(buffer.frameLength)))
        }
      }
      func level(_ ch: Int, _ hz: Double, at time: Double) -> Double {
        let start = Int(time * Double(rate)) - rate / 20
        let count = rate / 10
        var sine = 0.0
        var cosine = 0.0
        for i in 0..<count {
          let angle = 2 * Double.pi * hz * Double(i) / Double(rate)
          let sample = Double(channels[ch][start + i])
          sine += sample * sin(angle)
          cosine += sample * cos(angle)
        }
        return 2 * hypot(sine, cosine) / (Double(count) * 0.18 * 0.7)
      }
      let halfway = plan.delay + plan.seconds * 0.5
      let later = plan.delay + plan.seconds * 0.75
      let bass = level(1, 60, at: later)
      let kick = level(1, 120, at: later)
      let high = level(1, 2000, at: later)
      print(String(format: "Incoming at 75%% of %@ blend (solo = 1): 60 Hz %.3f, 120 Hz %.3f, 2 kHz %.3f",
        short ? "short" : "beat", bass, kick, high))
      try require(
        level(1, 60, at: halfway) < 0.08 && level(0, 60, at: halfway) < 0.26,
        "both bass contributions controlled at the exchange")
      try require(
        bass < 0.10 && kick < 0.27 && high > 0.90,
        "sub-bass and kick stay tucked through three quarters while the upper band blends in")
      let returning = level(1, 60, at: plan.delay + plan.seconds * 0.875)
      try require((0.38...0.55).contains(returning), "bass returns progressively over the final quarter")
      try require(
        abs(level(1, 60, at: plan.delay + plan.seconds + 0.08) - 1) < 0.01 &&
        abs(level(1, 120, at: plan.delay + plan.seconds + 0.08) - 1) < 0.01,
        "incoming bass returns to unity after handover")
    }
  }
}
