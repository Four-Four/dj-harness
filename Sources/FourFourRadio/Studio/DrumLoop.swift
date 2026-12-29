import Foundation

/// The stored score contains the exact cuts and patches it uses. Evicting a pad
/// or editing another version cannot change a rehearsal or a saved arrangement.
struct DrumLoop: Codable, Equatable, Sendable {
  typealias Cut = RadioSampleBank.Cut
  struct Lane: Codable, Equatable, Sendable {
    var name, sound: String
    var grid: String?
    var step_beats, repeat_beats: Double?
    var hits: [SamplePattern.Hit]?
    var root: String?
    var gain, pan: Float?
    var choke: String?
    var order: [Int]?
    var fit: Bool?
    // The actual events are stored in hits. No source audio or model
    // needs to be available to replay or retime a borrowed rhythm.
    var borrowed: GrooveTransfer.Origin?

    func pattern(beats: Int, swing: Double) throws -> SamplePattern {
      guard (1...24).contains(name.count), !name.contains(where: { $0.isNewline }),
            (0...1).contains(gain ?? 1), (-1...1).contains(pan ?? 0),
            choke.map({ (1...24).contains($0.count) }) ?? true else {
        throw PlayerIssue("Use lane and choke names of 1–24 characters, gain 0–1 and pan −1…1.")
      }
      guard order == nil, fit == nil else { throw PlayerIssue("Use order with a slice_set.") }
      var pattern = SamplePattern(key:sound,hits:hits,repeat_beats:repeat_beats,
                                  swing:borrowed == nil ? swing : 0,root:root)
      if let grid {
        let step = step_beats ?? 0.25
        let cells = grid.filter { !$0.isWhitespace && $0 != "|" }
        guard hits == nil, (1.0/64...4).contains(step), (1...128).contains(cells.count) else {
          throw PlayerIssue("Use grid or hits, 1–128 cells and step_beats 1/64–4.")
        }
        var notes = [SamplePattern.Hit]()
        for (i,cell) in cells.enumerated() {
          let v: Float
          switch cell {
          case ".", "-": continue
          case "x": v = 0.76
          case "X": v = 1
          case "1"..."9":
            guard let n = cell.wholeNumberValue else { throw PlayerIssue("Invalid velocity.") }
            v = Float(n)/9
          default: throw PlayerIssue("Use . for rest, x for hit, X for accent or 1–9 for velocity.")
          }
          notes.append(.init(beat:Double(i)*step,velocity:v))
        }
        pattern.hits = notes
        pattern.repeat_beats = repeat_beats ?? Double(cells.count)*step
      } else if hits == nil || step_beats != nil {
        throw PlayerIssue("Each lane needs grid or hits. step_beats applies only to grids.")
      }
      try pattern.validate(length:beats)
      return pattern
    }
  }
  var beats: Int
  var bpm, swing: Double
  var lanes: [Lane]
  var sources: [Cut]
  var morph: Morph?

  // Compiled once with the audio. The deck strip can display the actual
  // sixteenths in each bar without decoding grids on the output thread.
  struct Rhythm: Sendable {
    let masks: [UInt16]
    let attacks: [Int]
    let framesPerBeat: Double
    let slices: [SliceLane.Marker]
    let sliceLane: String?
    init(_ offsets: Set<Int>, beats: Int, frames: Double, slices: [SliceLane.Marker] = [], lane: String? = nil) {
      self.slices = slices
      sliceLane = lane
      framesPerBeat = frames
      attacks = offsets.sorted()
      var bars = Array(repeating:UInt16.zero,count:(beats+3)/4)
      for frame in offsets {
        let cell = min(4*beats-1,Int((Double(frame)+0.5)*4/frames))
        bars[cell/16] |= 1 << (cell%16)
      }
      masks = bars
    }

    // The first active slice lane drives the display. The marker clock
    // includes rests and edits inside a continuous stretch of sound.
    func slice(at frame: Int) -> Int? {
      var low = 0, high = slices.count
      while low < high {
        let mid = (low+high)/2
        if slices[mid].frame <= frame { low = mid+1 } else { high = mid }
      }
      return low > 0 ? slices[low-1].number : nil
    }
  }

  func checkSources(_ songs: [String:Song], requireAll: Bool) throws {
    for source in sources where source.patch == nil {
      guard let song = songs[source.id] else {
        if requireAll { throw PlayerIssue("Missing recording for \(source.name).") }
        continue
      }
      let intent = song.mixIntent, t = source.start_seconds
      guard (0...86400).contains(t), (0.02...8).contains(source.seconds),
            intent.permitsSample(from:t,to:t+source.seconds) else {
        throw PlayerIssue("The pattern uses protected music or conflicts with cue limits on \(source.name).")
      }
    }
  }

  func render(_ cut: Cut, songs: [String:Song], monitor: LaneMonitor? = nil) throws -> RadioSample {
    guard (1...(morph == nil ? 16 : 64)).contains(beats), (40...300).contains(bpm), (0...1).contains(swing),
          morph == nil || Double(beats)*60/bpm <= 40,
          (1...12).contains(lanes.count), Set(lanes.map(\.name)).count == lanes.count,
          sources.count <= 32, sources.allSatisfy({ $0.masterIDs == nil && $0.loop == nil }),
          Set(sources.map(\.key)).count == sources.count else {
      throw PlayerIssue("Use 1–16 beats, 40–300 bpm, swing 0–1 and 1–12 uniquely named lanes. Use library cuts, stems, patches or drum voices.")
    }
    try checkSources(songs,requireAll:true)
    let beat = 60/bpm, frames = beat*MixDeck.hz
    var output = Array(repeating:SIMD2<Float>.zero,count:Int((Double(beats)*frames).rounded()))
    var sounds = [String:RadioSample](), groups = [String:[Int]](), offsets = Set<Int>()
    var parts = [(SampleSequence,Lane)]()
    var articulationFrames = 0, sourceFrames = 0
    var prepared = [SliceLane.Part](), markers = [SliceLane.Marker]()
    var sliceLane: String?
    for lane in lanes {
      if lane.order != nil {
        let sliced = try SliceLane(lane,from:sources,beats:beats,bpm:bpm,swing:swing)
        prepared += sliced.parts
        if markers.isEmpty && lane.gain != 0 {
          markers = sliced.markers
          sliceLane = lane.name
        }
      } else {
        prepared.append(.init(lane:lane,cut:sources.first(where:{ $0.key == lane.sound })))
      }
    }
    var readers = [String:RadioSample.Input]()
    for part in prepared {
      try Task.checkCancellation()
      let lane = part.lane
      let pattern = try lane.pattern(beats:beats,swing:swing)
      let audio: RadioSample
      if let existing = sounds[lane.sound] {
        audio = existing
      } else if let voice = DrumPatch.Voice(rawValue:lane.sound) {
        audio = try RadioSample.patch(DrumPatch(voice:voice),name:lane.sound,key:lane.sound)
      } else if let source = part.cut {
        if let patch = source.patch {
          audio = try RadioSample.patch(patch,name:source.name,key:source.key)
        } else if let song = songs[source.id] {
          let input: RadioSample.Input
          if let existing = readers[song.id], existing.stem == source.stem, existing.key == source.stem_set {
            input = existing
          } else {
            input = try RadioSample.Input(song,stem:source.stem,set:source.stem_set,preferBest:false)
            readers[song.id] = input
          }
          audio = try RadioSample.read(input,name:source.name,start:source.start_seconds,seconds:source.seconds,
                                       saved:source,allowSilence:false,sourceBeats:source.sourceBeats)
        } else { throw PlayerIssue("Missing lane source.") }
      } else { throw PlayerIssue("Unknown sound \(lane.sound). Check sample_bank or list the drum voices.") }
      try audio.cut.patch?.checkSteps(pattern)
      if sounds[lane.sound] == nil {
        sourceFrames += audio.frames.count
        guard sourceFrames <= 96*Int(MixDeck.hz) else {
          throw PlayerIssue("Use at most 96 seconds of distinct source audio in one pattern.")
        }
        sounds[lane.sound] = audio
      }
      if lane.gain == 0 { continue }
      // The duration controls can produce many pitch-preserving versions
      // from a single recording. Bound their combined working set per kit.
      let stretches = try pattern.stretches(sourceFrames:audio.frames.count,beat:beat)
      articulationFrames += Set(stretches.compactMap { $0 }).reduce(0) { $0 + $1.frames }
      guard articulationFrames <= 96*Int(MixDeck.hz) else {
        throw PlayerIssue("Reduce the pattern to 96 seconds of distinct time-stretched sounds.")
      }
      let sequence = try SampleSequence(audio,pattern:pattern,start:0,end:beats,beat:beat)
      let hits = sequence.attacks
      offsets.formUnion(hits)
      if let group = lane.choke { groups[group,default:[]] += hits }
      parts.append((sequence,lane))
    }
    for group in Array(groups.keys) {
      let hits = groups[group] ?? []
      guard Set(hits).count == hits.count else { throw PlayerIssue("Two hits in choke group \(group) coincide. Move one or remove choke.") }
      groups[group] = hits.sorted()
    }
    var selected = monitor == nil ? [] : Array(repeating:SIMD2<Float>.zero,count:output.count)
    for (sequence,lane) in parts {
      if let group = lane.choke, let times = groups[group] { sequence.choke(at:times) }
      let pan = lane.pan ?? 0
      let gain = SIMD2(min(1,1-pan),min(1,1+pan)) * (lane.gain ?? 0.7)
      try sequence.overlay(&output,gain:gain,monitor:&selected,include:monitor?.names.contains(lane.name) == true)
    }
    let fullPeak = try RadioSample.checkedPeak(output)
    var peak = fullPeak
    if monitor != nil {
      output = selected
      selected = []
      peak = try RadioSample.checkedPeak(output,allowSilence:true)
    }
    // Preserve the full kit's gain in solo. Removing a cancelling sound
    // can raise the peak. Report any extra attenuation used in that case.
    let reference = max(fullPeak,peak)
    if reference > 0.88 {
      let trim = 0.88/reference
      for i in output.indices { output[i] *= trim }
      peak = peak == reference ? 0.88 : peak*trim
    }
    var pad = RadioSample(cut:cut,frames:output,peak:peak,duration:cut.seconds,
                          rhythm:Rhythm(offsets,beats:beats,frames:frames,slices:markers,lane:sliceLane))
    if monitor != nil && reference > max(0.88,fullPeak) {
      pad.monitorTrimDB = 20*log10(Double(max(0.88,fullPeak)/reference))
    }
    return pad
  }
}

extension RadioSample {
  static func checkedPeak(_ samples: [SIMD2<Float>], allowSilence: Bool = false) throws -> Float {
    var peak: Float = 0
    for v in samples {
      guard v.x.isFinite, v.y.isFinite else { throw PlayerIssue("Invalid instrument audio.") }
      peak = max(peak,abs(v.x),abs(v.y))
    }
    guard allowSilence || peak > 0.00001 else { throw PlayerIssue("The instrument is silent. Check hits and levels.") }
    return peak
  }

  static func patch(_ patch: DrumPatch, name: String, key: String) throws -> Self {
    let audio = try patch.render()
    try patch.checkTimbre(audio)
    let seconds = Double(audio.count)/MixDeck.hz
    let cut = Cut(key:key,name:name,id:key,stem:nil,start_seconds:0,seconds:seconds,modified:nil,size:nil,
                  title:patch.voice?.rawValue ?? (patch.pcm16 == nil ? "Wavetable" : "PCM"),artist:"Sampler",patch:patch)
    return Self(cut:cut,frames:audio,peak:try checkedPeak(audio),duration:seconds)
  }

  static func instrument(_ source: Cut, songs: [String:Song], bpm: Double? = nil,
                         monitor: LaneMonitor? = nil) throws -> Self {
    guard source.id == source.key, source.masterIDs == nil, source.stem == nil, source.start_seconds == 0 else {
      throw PlayerIssue("Invalid instrument reference.")
    }
    if let patch = source.patch, source.loop == nil {
      return try Self.patch(patch,name:source.name,key:source.key)
    }
    guard var loop = source.loop, source.patch == nil else { throw PlayerIssue("Missing instrument definition.") }
    if let bpm { loop.bpm = bpm }
    let cut = Cut(key:source.key,name:source.name,id:source.key,stem:nil,start_seconds:0,
                  seconds:Double(loop.beats)*60/loop.bpm,modified:nil,size:nil,
                  title:loop.lanes.map(\.name).joined(separator:" + "),artist:"Sequencer",loop:loop)
    return try loop.render(cut,songs:songs,monitor:monitor)
  }
}
