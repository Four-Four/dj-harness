import AVFoundation
import RadioBackend

extension Diagnostics {
  /// Two pulse tracks with sixteen-bar changes in the arrangement. Exercise
  /// the same file analysis, placement and PCM transport used by the player.
  static func checkMixPoints(in root: URL) throws {
    let hz = 12_000
    let format = AVAudioFormat(standardFormatWithSampleRate: Double(hz), channels: 1)!
    func song(_ name: String, phase: Double, seconds: Int = 288) throws -> Song {
      let url = root.appendingPathComponent(name + ".caf")
      let file = try AVAudioFile(forWriting: url, settings: format.settings)
      let second = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(hz))!
      second.frameLength = second.frameCapacity
      let samples = second.floatChannelData![0]
      for s in 0..<seconds {
        let quiet = ((s / 32) % 3) == 1
        for n in 0..<hz {
          let t = Double(n) / Double(hz)
          let beat = (t - phase + 0.5).truncatingRemainder(dividingBy: 0.5)
          let kick = sin(2 * .pi * 72 * beat) * exp(-beat * 32)
          let hat = sin(2 * .pi * 1580 * t) * exp(-((beat + 0.25).truncatingRemainder(dividingBy: 0.5)) * 60)
          samples[n] = Float((quiet ? 0.09 : 0.45) * kick + 0.08 * hat)
        }
        try file.write(from: second)
      }
      return Song(id: name, title: name, genre: "House", key: "8A", bpm: 120, duration: Double(seconds), url: url)
    }
    let a = try song("Pulse A", phase: 0), b = try song("Pulse B", phase: 0.125)
    func track(_ song: Song, shift: Double) throws -> RadioMixPlacement.Track {
      let cached = root.appendingPathComponent(song.id + ".plist")
      let result = try RadioMixPlacement.prepare(url: song.url, id: song.id, title: song.title,
        genre: song.genre, key: song.key, bpm: song.bpm, duration: song.duration,
        beatTimes: (0..<Int(song.duration * 2)).map { Double($0) * 0.5 + shift }, firstDownbeat: 0,
        mixerRecord: nil, radioCache: cached)
      guard let result else { throw PlayerIssue("Missing phrase analysis for " + song.id) }
      try require(FileManager.default.fileExists(atPath: cached.path), "cold phrase analysis is cached")
      return result
    }
    let first = try track(a, shift: 0), next = try track(b, shift: 0.125)
    guard let firstChange = first.listeningPosition(at: 0)?.upcoming.first else {
      throw PlayerIssue("The test recording has no upcoming section for the DJ.")
    }
    let atChange = first.listeningPosition(at: firstChange.start)
    try require(atChange?.currentSection == firstChange.section &&
                first.listeningPosition(at: 16)?.bar == 9 && first.listeningPosition(at: 16)?.beatInBar == 1,
                "bar and section follow the audible playhead across the boundary")
    guard let points = try RadioMixPlacement.choose(from: first, position: 8, soloStart: 0,
      to: next, id: b.id) else { throw PlayerIssue("No Best placement for the pulse fixtures.") }
    try require(points.exit > 32 && points.exit < a.duration - 12 && points.bars >= 16,
      "planner leaves solo play and finds an exit before the end blend")
    let phraseDifference = (points.exit - (points.entry - 0.125)) / 32
    try require(abs(phraseDifference - phraseDifference.rounded()) < 0.001, "matching phrase positions")
    let warm = try track(b, shift: 0.125)
    let again = try RadioMixPlacement.choose(from: first, position: 8, soloStart: 0, to: warm, id: b.id)
    try require(again?.exit == points.exit && again?.entry == points.entry, "cached placement")
    let sourceIntent = MixIntent(playThrough: 100, exitBefore: 256, overlapBars: 16, protected: [120..<134])
    let destinationIntent = MixIntent(enterAfter: 20, protected: [166..<177])
    guard let directed = try RadioMixPlacement.choose(from: first, position: 8, soloStart: 0, to: warm, id: b.id,
        window: sourceIntent.window(into: destinationIntent)) else {
      throw PlayerIssue("The director's timing window rejected all safe phrase placements.")
    }
    try require(directed.exit >= 134 && directed.exit + directed.sourceSpan <= 256 && directed.entry >= 20 &&
                directed.entry + directed.sourceSpan * directed.rateRatio <= 166 && directed.bars == 16,
                "safe directed exit, arrival and preferred overlap")
    let impossible = try RadioMixPlacement.choose(from: first, position: 8, soloStart: 0, to: warm, id: b.id,
      window: .init(earliestExit: 155, latestFinish: 160))
    try require(impossible == nil, "no phrase blend can erase a protected passage")
    let tooLate = try RadioMixPlacement.choose(from: first, position: 287, soloStart: 0, to: warm, id: b.id)
    try require(tooLate == nil, "no phrase fits after a late seek")
    // At 120 BPM the same short record fits either an early 32-bar mix or
    // 16 bars after the listener asks to hear the opening uninterrupted.
    let short = try song("Short pulse", phase: 0, seconds: 88)
    let shortTrack = try track(short, shift: 0)
    let shortPoints = try RadioMixPlacement.choose(from: shortTrack, position: 8, soloStart: 0, to: next, id: b.id)
    try require(shortPoints.map { abs($0.exit - 16) < 0.001 && abs($0.entry - 16.125) < 0.001 &&
                $0.bars == 32 && abs($0.sourceSpan - 64) < 0.001 && $0.exit + $0.sourceSpan < short.duration } == true,
                "short record supports a full 32-bar blend without forced solo time")
    let protectedPoints = try RadioMixPlacement.choose(from: shortTrack, position: 8, soloStart: 0, to: next,
      id: b.id, window: .init(earliestExit: 40))
    try require(protectedPoints.map { (40..<53).contains($0.exit) && $0.bars == 16 && $0.exit + $0.sourceSpan < short.duration } == true,
                "short record respects a protected opening and fits a 16-bar mix-out")
    let probes: [(String, RadioMixPlacement.Points?)] = [
      ("normal", points), ("cached", again), ("directed", directed), ("short", shortPoints),
      ("protected", protectedPoints), ("blocked", impossible), ("late", tooLate)
    ]
    for (name, plan) in probes {
      let detail = plan.map { "exit=\($0.exit) entry=\($0.entry) bars=\($0.bars) span=\($0.sourceSpan) rate=\($0.rateRatio)" }
      print("Placement \(name) · \(detail ?? "none")")
    }
    let bus = MixBus(), out = try MixDeck(a), inc = try MixDeck(b)
    bus.current = out
    bus.queued = inc
    let pcm = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: MixDeck.hz, channels: 2)!,
      frameCapacity: 480)!
    try out.seek(points.exit - 1.25)
    bus.scheduledPoints = ScheduledMix(points)
    let bufferedHead = bus.snapshot
    let entryLabel = " · In at " + radioTime(points.entry)
    for _ in 0..<55 { try bus.render(into: pcm) }
    let later = bus.snapshot
    try require(bufferedHead.plannedMixPoints.label(at: bufferedHead.position) == "Out in 0:02" + entryLabel &&
                later.plannedMixPoints.label(at: later.position) == "Out in 0:01" + entryLabel,
                "displayed countdown follows each rendered playhead and preserves the incoming cue")
    try out.seek(points.exit - 0.025)
    try bus.render(into: pcm)
    try require(bus.plan == nil && inc.position == 0, "incoming deck waits for mix out")
    try bus.render(into: pcm)
    try bus.render(into: pcm)
    try require(bus.snapshot.mix == "Phrase mix" && abs(inc.position - points.entry - 0.005) < 0.0001,
      "incoming starts at the planned sample inside the output buffer")
    try require(bus.snapshot.plannedMixPoints == .idle && bufferedHead.plannedMixPoints == MixPointStatus(points),
                "pre-blend audio keeps its countdown after the renderer begins the mix")
    for _ in 0..<Int(ceil(points.sourceSpan * 100)) where bus.current === out {
      try bus.render(into: pcm)
      try require(pcm.frameLength == pcm.frameCapacity, "unbroken PCM through the handover")
    }
    try require(bus.current === inc && bus.queued == nil, "planned handover completes")
    bus.current = out
    bus.queued = inc
    bus.scheduledPoints = ScheduledMix(points)
    _ = try bus.seek(to: 12, on: out, rate: 1)
    try require(bus.scheduledPoints == nil && bus.plan == nil, "seek discards old mix points")
    bus.scheduledPoints = ScheduledMix(points)
    try bus.begin(prompt: true)
    try require(bus.scheduledPoints == nil && bus.plan!.delay < 2.5, "Next overrides scheduled exit")
    let fallback = MixBus()
    fallback.mixPointsEnabled = true
    let from = try MixDeck(a), to = try MixDeck(b)
    from.updateIntent(.init(enterAfter: 10, exitBefore: 164, protected: [150..<160]))
    to.updateIntent(.init(enterAfter: 40, protected: [43..<50]))
    try fallback.start(from)
    try require(abs(from.position - 10) < 0.001, "opening record honours entry")
    fallback.queued = to
    try from.seek(159.95)
    for _ in 0..<4 { try fallback.render(into: pcm) }
    try require(fallback.plan == nil, "short handover waits through the protected passage")
    for _ in 0..<3 { try fallback.render(into: pcm) }
    guard let shortPlan = fallback.plan else { throw PlayerIssue("No directed fallback handover.") }
    try require(shortPlan.entry >= 40 && shortPlan.entry + shortPlan.seconds * shortPlan.rate <= 43 &&
                shortPlan.delay + shortPlan.seconds <= 4.001, "fallback preserves entry, arrival and exit bounds")
    for _ in 0..<406 where fallback.current === from { try fallback.render(into: pcm) }
    try require(fallback.current === to && from.position <= 164.001 && to.position <= 43.02,
                "bounded handover completes on the same output clock")
    print("PASS: Best placement and PCM handover, out \(points.exit)s · in \(points.entry)s · \(points.bars) bars.")
  }
}
