import Foundation

// One independent voice on the sampler channel. Precompute absolute frame boundaries from
// the passage origin, including fractional starts, so repeats never drift.
final class SampleSequence {
  // Interpolate between source frames for pitched hits. When pitching up,
  // attenuate frequencies that would fold back into the output. Build the
  // phase tables during preparation, never on a trigger.
  struct Kernel {
    static let width = 32
    static let phases = 256
    let taps: [Float]

    init(rate: Double) {
      let cutoff = min(1, 0.92/rate)
      var table = [Float]()
      for phase in 0..<Self.phases {
        let start = table.count
        var sum: Float = 0
        for i in 0..<Self.width {
          let x = Double(i-15)-Double(phase)/Double(Self.phases)
          let angle = Double.pi*x*cutoff
          let sinc = angle == 0 ? 1 : sin(angle)/angle
          let window = 0.5+0.5*cos(Double.pi*x/16)
          let value = Float(sinc*window)
          table.append(value)
          sum += value
        }
        for i in start..<table.count { table[i] /= sum }
      }
      taps = table
    }

    func read(_ audio: [SIMD2<Float>], position: Double) -> SIMD2<Float> {
      let index = Int(position)
      let offset = Self.width * Int((position-Double(index))*Double(Self.phases))
      var result = SIMD2<Float>.zero
      for i in max(0,15-index)..<min(Self.width,audio.count+15-index) {
        result += audio[index+i-15]*taps[offset+i]
      }
      return result
    }
  }

  private struct Event {
    let first: Int
    var end: Int
    let step: Double
    let number: Int
    let gain: Float
    let kernel: Int
    let version: Int
  }
  private let audio: RadioSample
  private let pattern: SamplePattern
  private let framesPerBeat: Double
  private let origin: Double
  private let span: Double
  private var events: [Event]
  private let kernels: [Kernel]
  private let versions: [[SIMD2<Float>]]
  private var cursor = -1
  private let masks: [UInt16]

  init(_ audio: RadioSample, pattern: SamplePattern, start: Int, end: Int, beat: Double) throws {
    try pattern.validate(length:end-start)
    self.audio = audio
    self.pattern = pattern
    let framesPerBeat = beat*MixDeck.hz
    self.framesPerBeat = framesPerBeat
    origin = Double(start)
    span = pattern.repeat_beats ?? Double(end-start)
    let last = Int((Double(end)*framesPerBeat).rounded())
    let steps = pattern.steps
    let stretches = try pattern.stretches(sourceFrames:audio.frames.count,beat:beat)
    let pitches = Set(steps.map(pattern.pitch)).subtracting([0]).sorted()
    kernels = pitches.map { Kernel(rate:pow(2,Double($0)/12)) }
    var sounds = [[SIMD2<Float>]](), indices = [SampleStretch:Int]()
    var triggers = [(time:Double,rate:Double,kernel:Int,version:Int,length:Int)]()
    for (h,stretch) in zip(steps,stretches) {
      let pitch = pattern.pitch(h), rate = pow(2,Double(pitch)/12)
      let k = pitches.firstIndex(of:pitch) ?? -1
      if let spec = stretch {
        let index = indices[spec] ?? sounds.count
        if index == sounds.count {
          indices[spec] = index
          let source = audio.frames
          let kernel = k >= 0 ? kernels[k] : nil
          sounds.append(try spec.render(source) { position in
            kernel?.read(source,position:position) ?? source[Int(position)]
          })
        }
        triggers.append((pattern.time(h),1,-1,index,spec.frames))
      } else {
        triggers.append((pattern.time(h),rate,k,-1,Int(ceil(Double(audio.frames.count)/rate))))
      }
    }
    versions = sounds
    var result = [Event](), patterns = [UInt16]()
    let cycles = Int(ceil(Double(end-start)/span))
    for cycle in 0..<cycles {
      var dots: UInt16 = 0
      for (i,h) in steps.enumerated() where h.plays(cycle) {
        let beat = triggers[i].time
        let position = origin + Double(cycle)*span + beat
        let first = Int((position*framesPerBeat).rounded())
        guard first < last else { break }
        let rate = triggers[i].rate
        let limit = first + triggers[i].length
        let gate = h.gate.map { Int(((position+$0)*framesPerBeat).rounded()) } ?? last
        if !result.isEmpty, result[result.count-1].end > first { result[result.count-1].end = first }
        result.append(Event(first:first,end:min(last,limit,gate),step:h.reverse == true ? -rate : rate,
                            number:i,gain:h.velocity ?? 1,kernel:triggers[i].kernel,version:triggers[i].version))
        dots |= 1 << min(15,Int(beat/span*16))
      }
      patterns.append(dots)
    }
    masks = patterns
    events = result
  }

  // During offline pattern preparation all lanes use the same frame origin.
  // A second lane in a choke group closes the first with its usual gate ramp.
  var attacks: [Int] { events.filter { $0.gain > 0 }.map(\.first) }
  func choke(at frames: [Int]) {
    var i = 0
    for j in events.indices {
      while i < frames.count && frames[i] <= events[j].first { i += 1 }
      if i == frames.count { break }
      events[j].end = min(events[j].end,frames[i])
    }
  }

  func overlay(_ output: inout [SIMD2<Float>], gain: SIMD2<Float>) throws {
    for hit in events where hit.gain > 0 {
      for frame in hit.first..<hit.end {
        if frame % 4096 == 0 { try Task.checkCancellation() }
        output[frame] += gain*sample(frame)
      }
    }
  }

  func sample(_ frame: Int) -> SIMD2<Float> {
    while cursor+1 < events.count, events[cursor+1].first <= frame { cursor += 1 }
    guard cursor >= 0 else { return .zero }
    let h = events[cursor]
    guard frame < h.end else { return .zero }
    let age = frame-h.first
    let offset = Double(age)*h.step
    let source = h.version < 0 ? audio.frames : versions[h.version]
    let last = source.count-1
    let position = min(Double(last),max(0,h.step < 0 ? Double(last)+offset : offset))
    let value = h.kernel < 0 ? source[Int(position)] : kernels[h.kernel].read(source,position:position)
    // Smooth the cut, gate and retrigger without smearing a percussion attack.
    let level = min(1,Float(age)/24,Float(h.end-1-frame)/96)
    return value * (h.gain*level)
  }

  // Called once per block after rendering. Keep very short one-shots visible
  // even when both edges fell inside a single hardware buffer.
  func display(from start: Int, through end: Int) -> DeckMonitor.Sample {
    let event = cursor < 0 ? nil : events[cursor]
    let active = event.map { $0.end > start && $0.first < end } ?? false
    let step = event.map { pattern.steps[$0.number] }
    let pos = max(0,Double(max(start,event?.first ?? start))/framesPerBeat-origin)
    let fraction = pos.truncatingRemainder(dividingBy:span)/span
    if let rhythm = audio.rhythm {
      let h = event
      let scale = h.map { $0.version < 0 ? abs($0.step) : Double(audio.frames.count)/Double(versions[$0.version].count) } ?? 1
      let elapsed = Int(Double(max(0,end-1-(h?.first ?? end)))*scale)
      let last = audio.frames.count-1
      let reversed = step?.reverse == true
      let position = reversed ? max(0,last-elapsed) : min(elapsed,last)
      let cell = Int((Double(position)+0.5)*4/rhythm.framesPerBeat)
      let bar = min(cell/16,rhythm.masks.count-1)
      var lo = 0, hi = rhythm.attacks.count
      while lo < hi {
        let i = (lo+hi)/2
        if rhythm.attacks[i] <= position { lo = i+1 } else { hi = i }
      }
      return .init(name:audio.cut.name,key:audio.cut.key,source:0,length:audio.cut.seconds,
                   pattern:rhythm.masks[bar],cell:cell%16,number:h == nil ? 0 : lo,total:rhythm.attacks.count,
                   repeatBeats:pattern.repeat_beats,playing:active,pitch:step.map(pattern.pitch) ?? 0,
                   reverse:reversed,velocity:step?.velocity ?? 1,instrument:"Pattern")
    }
    return .init(name:audio.cut.name,key:audio.cut.key,source:audio.cut.start_seconds,length:audio.cut.seconds,
                 pattern:masks[min(masks.count-1,Int(pos/span))],cell:min(15,Int(fraction*16)),number:(event?.number ?? -1)+1,
                 total:pattern.steps.count,repeatBeats:pattern.repeat_beats,playing:active,
                 pitch:step.map(pattern.pitch) ?? 0,reverse:step?.reverse ?? false,velocity:step?.velocity ?? 1,
                 instrument:audio.cut.patch == nil ? nil : "Patch")
  }
}
