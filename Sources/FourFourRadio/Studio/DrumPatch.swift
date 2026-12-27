import Foundation

/// A deterministic, single-hit instrument. Patches travel as data. There is no
/// script interpreter, file path or network loader on the audio side.
struct DrumPatch: Codable, Equatable, Sendable {
  enum Voice: String, Codable, CaseIterable, Sendable {
    case kick, snare, clap, hat, open_hat, shaker, rim, tom, bell, tone, noise

    // Frequency, initial frequency, sweep time, release time, noise and low pass.
    var defaults: (hz: Double, start: Double, sweep: Double, decay: Double, noise: Double, cutoff: Double) {
      switch self {
      case .kick:     return (49,195,18,510,0.025,3500)
      case .snare:    return (185,315,13,270,0.74,9500)
      case .clap:     return (410,410,1,290,1,5400)
      case .hat:      return (420,420,1,86,0.72,15000)
      case .open_hat: return (420,420,1,540,0.75,15500)
      case .shaker:   return (600,600,1,145,1,11500)
      case .rim:      return (740,970,3,93,0.14,8500)
      case .tom:      return (108,180,34,430,0.04,4300)
      case .bell:     return (540,540,1,740,0.02,9000)
      case .tone:     return (261.626,261.626,1,600,0,15000)
      case .noise:    return (440,440,1,320,1,16500)
      }
    }
  }
  var voice: Voice?
  var hz, start_hz, sweep_ms, decay_ms, attack_ms, noise, cutoff_hz, drive: Double?
  var wave: [Float]?
  var pcm16: String?
  var sample_rate: Int?

  func render() throws -> [SIMD2<Float>] {
    if let pcm16 {
      guard self == Self(pcm16:pcm16,sample_rate:sample_rate),
            let rate = sample_rate, (8000...48000).contains(rate), pcm16.utf8.count <= 21848,
            let bytes = Data(base64Encoded:pcm16), bytes.count <= 16384, bytes.count%2 == 0,
            bytes.count >= Int(ceil(Double(rate)*0.02))*2 else {
        throw PlayerIssue("Send only pcm16 and sample_rate. Use base64 little-endian signed mono PCM, 8–48 kHz, at least 20 ms and at most 8192 samples.")
      }
      let source = stride(from:0,to:bytes.count,by:2).map { i -> SIMD2<Float> in
        let bits = UInt16(bytes[i]) | UInt16(bytes[i+1]) << 8
        return SIMD2(repeating:Float(Int16(bitPattern:bits))/32768)
      }
      if Double(rate) == MixDeck.hz { return source }
      let step = Double(rate)/MixDeck.hz
      let kernel = SampleSequence.Kernel(rate:step)
      return (0..<Int((Double(source.count)/step).rounded())).map {
        kernel.read(source,position:min(Double(source.count-1),Double($0)*step))
      }
    }
    guard sample_rate == nil, voice != nil || wave != nil else {
      throw PlayerIssue("Specify a drum voice, one waveform cycle or a PCM sample.")
    }
    let kind = voice ?? .tone, d = kind.defaults
    let base = hz ?? d.hz, initial = start_hz ?? (d.start == d.hz ? base : d.start)
    let sweep = sweep_ms ?? d.sweep, decay = decay_ms ?? d.decay
    let attack = attack_ms ?? (kind == .shaker ? 14 : 0.4)
    let mix = noise ?? d.noise, cutoff = cutoff_hz ?? d.cutoff, heat = drive ?? 0
    guard (20...4000).contains(base), (20...8000).contains(initial), (1...1000).contains(sweep),
          (20...3000).contains(decay), (0...500).contains(attack), (0...1).contains(mix),
          (60...20000).contains(cutoff), (0...1).contains(heat),
          wave.map({ (4...128).contains($0.count) && $0.allSatisfy { (-1...1).contains($0) } }) ?? true else {
      throw PlayerIssue("Check pitch, envelope, noise, cutoff, drive and waveform ranges.")
    }

    let rate = MixDeck.hz
    let count = Int(((attack+decay)*rate/1000).rounded())
    let highPass: Double
    switch kind {
    case .hat, .open_hat: highPass = 6100
    case .shaker: highPass = 4200
    case .clap: highPass = 820
    case .snare: highPass = 1150
    default: highPass = 30
    }
    let lo = 1-exp(-2 * .pi * cutoff/rate), hi = 1-exp(-2 * .pi * highPass/rate)
    let speed = exp(-1000/(rate*sweep))
    var delta = initial-base, phase = 0.0, low = 0.0, rumble = 0.0
    var state: UInt32 = 0x1ba5f00d
    var peak = 0.0
    var result = [SIMD2<Float>]()
    result.reserveCapacity(count)
    for i in 0..<count {
      if i % 4096 == 0 { try Task.checkCancellation() }
      let t = Double(i)*1000/rate
      state ^= state << 13
      state ^= state >> 17
      state ^= state << 5
      let random = Double(state)/Double(UInt32.max)*2-1
      rumble += hi*(random-rumble)
      let p = phase * 2 * Double.pi
      var tone: Double
      if let wave {
        let x = (phase-phase.rounded(.down))*Double(wave.count)
        let j = min(wave.count-1,Int(x))
        tone = Double(wave[j])+Double(wave[(j+1)%wave.count]-wave[j])*(x-Double(j))
      } else {
        switch kind {
        case .hat, .open_hat: tone = (sin(p*5.4)+sin(p*8.3)+sin(p*12.1)+sin(p*15.67))*0.25
        case .rim: tone = sin(p)+0.62*sin(p*1.56)+0.3*sin(p*2.8)
        case .bell: tone = sin(p+2.8*exp(-t/140)*sin(p*2.73))
        default: tone = sin(p)
        }
      }
      phase += (base+delta)/rate
      delta *= speed
      let env = min(1,t/max(0.05,attack))*exp(-5.5*max(0,t-attack)/decay)
      let burst = kind == .clap && t < 36 ? exp(-t.truncatingRemainder(dividingBy:12)/3.5) : 1
      let transient = kind == .kick || kind == .tom ? exp(-t/7) : 1
      let input = ((1-mix)*tone + mix*(random-rumble)*burst*transient)*env
      low += lo*(input-low)
      let y = (heat == 0 ? low : tanh(low*(1+heat*8))) * min(1,Double(count-1-i)/96)
      peak = max(peak,abs(y))
      result.append(SIMD2(repeating:Float(y)))
    }
    guard peak > 0.00001 else { throw PlayerIssue("The patch is silent.") }
    let scale = Float(0.78/peak)
    for i in result.indices { result[i] *= scale }
    return result
  }
}
