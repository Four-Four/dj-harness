import Foundation

/// Independent low, mid and high envelopes on the same beat clock as the decks.
enum MixArrangement: String, Codable, CaseIterable, Sendable {
  case blend, weave, relay, breakaway

  static func choose(report: TimingReport?, bars: Int) -> Self {
    guard let report, let predicted = report.predictedMS,
          abs(predicted-report.appliedMS) <= 10 else { return .blend }
    // Keep the foreground on the record with the more continuous rhythm.
    if report.incoming.local.hits < 16 { return .breakaway }
    if report.outgoing.local.hits < 16 { return .relay }
    if bars >= 16 && report.incoming.local.hits >= report.outgoing.local.hits { return .weave }
    return .relay
  }

  static var schema: Object {
    ["type":"string","enum":allCases.map(\.rawValue),
     "description":"Long overlaps. weave introduces hats then trades bass under the outgoing hook. relay hands over the lead first and changes drums later. breakaway clears the low end for a bar before the new phrase. blend is a gentle crossfade. Omit for automatic."]
  }
}

extension Overlap {
  mutating func arrange(_ choice: MixArrangement) {
    arrangement = choice
    switch choice {
    case .blend: bassOut = 0.5; bassIn = 0.75
    case .weave: bassOut = 0.5; bassIn = 0.5
    case .relay: bassOut = 0.625; bassIn = 0.625
    case .breakaway: bassIn = 0.75; bassOut = bassIn-4/Double(max(beats,16))
    }
  }
}

private typealias StereoFrame = SIMD2<Float>

/// Complementary differences of the dry, bass-cut and treble-only signals.
/// Equal gains on the three bands reconstruct the dry samples exactly.
struct PerformanceEQ {
  private var bass1 = StereoFrame.zero, bass2 = StereoFrame.zero
  private var mid1 = StereoFrame.zero, mid2 = StereoFrame.zero
  private static let low = Float(1-exp(-2 * Double.pi * 215 / MixDeck.hz))
  private static let high = Float(1-exp(-2 * Double.pi * 1950 / MixDeck.hz))

  typealias Split = (cut: SIMD2<Float>, top: SIMD2<Float>)

  mutating func split(_ dry: SIMD2<Float>) -> Split {
    let low = Self.low, high = Self.high
    let a = dry-bass1
    bass1 += a*low
    let b = a-bass2
    bass2 += b*low
    let cut = b*((1-low/2)*(1-low/2))
    let c = cut-mid1
    mid1 += c*high
    let d = c-mid2
    mid2 += d*high
    let top = d*((1-high/2)*(1-high/2))
    return (cut,top)
  }

  static func combine(_ dry: SIMD2<Float>, _ filtered: Split, _ gains: SIMD3<Float>) -> SIMD2<Float> {
    dry*gains.x + filtered.cut*(gains.y-gains.x) + filtered.top*(gains.z-gains.y)
  }

  mutating func sample(_ dry: SIMD2<Float>, _ gains: SIMD3<Float>) -> SIMD2<Float> {
    Self.combine(dry,split(dry),gains)
  }
}

struct MixPerformance {
  private var a = PerformanceEQ(), b = PerformanceEQ()
  private(set) var loopFrame = 0
  typealias Gains = (out:SIMD3<Float>, incoming:SIMD3<Float>)

  static func gains(_ p: Overlap, at t: Double) -> Gains {
    func ramp(_ start: Double, _ end: Double) -> Float {
      let v = Float(min(1,max(0,(t-start)/(end-start))))
      return v*v*(3-2*v)
    }
    let beat = 1 / Double(max(p.beats,16))
    // Bass has a single owner. The outgoing record clears just ahead of
    // the downbeat. Leave room for the first full incoming kick.
    let fall = min(p.bassOut,(p.arrangement == .breakaway ? 8 : 4)*beat)
    let rise = min(1-p.bassIn,(p.arrangement == .relay ? 1 : 2)*beat)
    // Preserve the pair's original automation under a temporary loop bass.
    // On release the right deck resumes even if the pair traded places.
    let main = p.loop?.swap?.mainLow(at:t) ?? 1
    let loA = (1-ramp(p.bassOut-fall,p.bassOut))*main
    let loB = ramp(p.bassIn,p.bassIn+rise)*main
    let midA, midB, highA, highB: Float
    switch p.arrangement {
    case .weave:
      // Tease the new hats, pull them back briefly, then let the new groove
      // run under the old hook. The new lead arrives after the bass exchange.
      highB = 0.64*ramp(0,0.17)-0.26*ramp(0.19,0.25)+0.62*ramp(0.26,0.59)
      highA = 1-0.47*ramp(0.04,0.23)-0.53*ramp(0.3,0.57)
      midA = 1-0.22*ramp(0.2,0.48)-0.78*ramp(0.56,1)
      midB = 0.18*ramp(0.14,0.36)+0.82*ramp(0.57,0.94)
    case .relay:
      midA = 1-ramp(0.16,0.52)
      midB = ramp(0.21,0.53)
      highA = 1-ramp(0.38,1)
      highB = 0.32*ramp(0,0.3)+0.68*ramp(0.42,0.83)
    case .breakaway:
      highA = 1-ramp(0.25,0.8)
      highB = 0.55*ramp(0,0.36)+0.45*ramp(0.66,0.78)
      midA = 1-ramp(0.35,0.74)
      midB = 0.27*ramp(0.08,0.35)+0.73*ramp(0.61,0.81)
    case .blend:
      midA = Float(cos(t * .pi/2)); highA = midA
      midB = Float(sin(t * .pi/2)); highB = midB
    }
    return (.init(loA,midA,highA), .init(loB,midB,highB))
  }

  // Keep stereo balance on exceptional peaks, including conventional blends.
  // The common 0.70 master trim puts the asymptote below full scale.
  static func limit(_ l: inout Float, _ r: inout Float) {
    let peak = max(abs(l),abs(r))
    if peak > 1.3 {
      let x = peak-1.3
      let trim = (1.3+0.12*x/(0.12+x))/peak
      l *= trim
      r *= trim
    }
  }

  // Expose the contributions already computed by the mixer. No second EQ pass.
  mutating func channels(_ out: SIMD2<Float>, _ inc: SIMD2<Float>, plan p: Overlap, t: Double)
    -> (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, Gains) {
    let g = Self.gains(p,at:t)
    let extra = p.loop?.sample(phase:t,frame:loopFrame) ?? .zero
    if p.loop != nil { loopFrame += 1 }
    return (a.sample(out,g.out), b.sample(inc,g.incoming), extra, g)
  }

  mutating func sample(_ out: SIMD2<Float>, _ inc: SIMD2<Float>, plan p: Overlap, t: Double) -> SIMD2<Float> {
    let (left,right,loop,_) = channels(out,inc,plan:p,t:t)
    return left + right + loop
  }
}
