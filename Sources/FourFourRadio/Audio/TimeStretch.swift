import Foundation

/// Nominal attack positions in 48 kHz output frames, relative to the cue.
struct BeatLock: Codable, Sendable {
  var first: Double
  let period: Double
}

/// Waveform-similarity overlap-add on the 48 kHz output timeline. The nominal
/// source position sets tempo. Audio within each grain plays at native pitch.
/// Both channels use the same splice, including on wide or anti-phase material.
final class TimeStretch {
  typealias Stereo = SIMD2<Float>
  private static let hop = 960
  private static let radius = 480
  private static let fade = (0..<hop).map { Float(0.5 - 0.5 * cos(.pi * Double($0) / Double(hop))) }
  private var tail = [Stereo](repeating: .zero, count: hop)
  private var block = [Stereo](repeating: .zero, count: hop)
  private var window = [Stereo](repeating: .zero, count: 2 * (hop + radius))
  struct Splice {
    let head: Double
    var tail: Double = 0
    var fade: Float = 1
  }
  private var grain = 0.0
  private var previous: Double?
  private var index = 0
  var lastSplice: Splice {
    let i = index == 0 ? Self.hop-1 : index-1
    let t = Double(i)/MixDeck.hz
    return Splice(head:grain+t,tail:(previous ?? 0)+t,fade:previous == nil ? 1 : Self.fade[i])
  }
  private var blockStart = 0
  private var finishing = false
  private(set) var active = false

  func reset() {
    index = 0
    blockStart = 0
    active = false
    finishing = false
  }

  func sample(at cursor: Double, sourceStep: Double, rate: Double, beatLock: BeatLock? = nil, read: (Double) throws -> Stereo)
    throws -> Stereo
  {
    if index == 0 {
      let search = (active || beatLock != nil) && rate != 1 ? Self.radius : 0
      let start = cursor - Double(search) * sourceStep
      for i in 0..<(2 * (Self.hop + search)) {
        window[i] = !active && i < search ? .zero : try read(start + Double(i) * sourceStep)
      }
      let offset: Int
      if search == 0 {
        offset = 0
      } else if let attack = attackFrame(beatLock, rate: rate) {
        // Neighbouring grains that contain one attack must read that attack
        // at the same output sample. Keep the rest of each grain at native pitch.
        let anchor = Int(((rate - 1) * attack).rounded())
        offset = search + min(search,max(-search,anchor))
      } else {
        offset = active ? bestOffset() : search
      }
      previous = active ? grain + Double(Self.hop)/MixDeck.hz : nil
      grain = (start / sourceStep + Double(offset))/MixDeck.hz
      blockStart += Self.hop
      for i in 0..<Self.hop {
        let head = window[offset + i]
        block[i] = active ? tail[i] + (head - tail[i]) * Self.fade[i] : head
        tail[i] = window[offset + Self.hop + i]
      }
      active = true
      finishing = rate == 1
    }
    if rate != 1 { finishing = false }
    let output = block[index]
    index += 1
    if index == Self.hop {
      index = 0
      if finishing { reset() }
    }
    return output
  }

  private func attackFrame(_ lock: BeatLock?, rate: Double) -> Double? {
    if let lock, lock.period > Double(Self.hop*2) {
      let distance = lock.first - Double(blockStart)
      let next = distance + ceil((-96-distance)/lock.period)*lock.period
      if next <= Double(2*Self.hop+96) { return next }
    }
    // Off-grid accents also need protection. Require a sharp rise in both
    // high-frequency energy and total power. Compare 2 ms with the prior 6 ms.
    var peak: Float = 0
    var found: Int?
    for j in stride(from: Self.radius, through: Self.radius+Self.hop*2, by: 96) {
      var before: Float = 0, after: Float = 0, past: Float = 0, now: Float = 0
      for k in stride(from:j-288,to:j+96,by:4) {
        let v = window[k]
        let d = v - window[k-1]
        if k < j { before += (d*d).sum(); past += (v*v).sum() }
        else { after += (d*d).sum(); now += (v*v).sum() }
      }
      if after > max(0.0001,before*4), now > max(0.002,past*1.5), after > peak {
        peak = after
        found = j-Self.radius
      }
    }
    return found.map { Double($0)/rate }
  }

  private func bestOffset() -> Int {
    var reference: Float = 0
    for i in stride(from: 0, to: Self.hop, by: 8) {
      reference += (tail[i] * tail[i]).sum()
    }
    guard reference > 1e-10 else { return Self.radius }
    func score(_ offset: Int) -> Float {
      var product = Stereo.zero
      var power = Stereo.zero
      for i in stride(from: 0, to: Self.hop, by: 8) {
        let head = window[offset + i]
        product += head * tail[i]
        power += head * head
      }
      let correlation = product.sum() / max(1e-12, sqrt(power.sum() * reference))
      return correlation - 0.002 * Float(abs(offset - Self.radius)) / Float(Self.radius)
    }
    var best = Self.radius
    var highest = score(best)
    func consider(_ n: Int) {
      let value = score(n)
      if value > highest {
        highest = value
        best = n
      }
    }
    for n in stride(from: 0, through: 2 * Self.radius, by: 4) { consider(n) }
    let coarse = best
    for n in max(0, coarse - 3)...min(2 * Self.radius, coarse + 3) { consider(n) }
    return best
  }
}
