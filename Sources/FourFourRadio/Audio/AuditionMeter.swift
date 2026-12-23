import Foundation

/// Instrument only the private audition bus. Taps the stretched decks before
/// EQ so reducing one deck's bass cannot masquerade as accurate alignment.
final class AuditionMeter {
  let attacks: AttackReview
  private let first: Int
  private let end: Int
  private let period: Double
  private var a = [Float]()
  private var b = [Float]()
  private var x: Float = 0, y: Float = 0

  init?(offset: Double, seconds: Int, plan: ScheduledMix) {
    let p = plan.overlap
    guard p.matched, p.beats > 0, p.style == .automatic else { return nil }
    let start = Int((offset*MixDeck.hz).rounded())
    first = max(0,start)
    end = min(Int(p.seconds*MixDeck.hz),start+Int(MixDeck.hz)*seconds)
    guard end > first else { return nil }
    period = p.seconds/Double(p.beats)
    attacks = AttackReview(start:first,count:end-first,period:period*MixDeck.hz,pair:true)
    a.reserveCapacity((end-first)/4)
    b.reserveCapacity((end-first)/4)
  }

  func add(_ l: Float, _ r: Float, _ il: Float, _ ir: Float, frame: Int) {
    guard frame >= first, frame < end else { return }
    x += l+r
    y += il+ir
    if (frame-first)%4 == 3 {
      a.append(x*0.125)
      b.append(y*0.125)
      x = 0
      y = 0
    }
  }

  func report() throws -> Object {
    let meter = try BeatTiming()
    let start = Double(first)/MixDeck.hz
    let stop = Double(end)/MixDeck.hz
    let beats = stride(from:ceil(start/period)*period,to:stop,by:period).map { $0-start }
    let out = try meter.measurePCM(a,at:beats), inc = try meter.measurePCM(b,at:beats)
    var data: Object = ["basis":"Rendered decks before EQ in this clip. Positive means incoming late.",
      "out_hits":out.hits,"in_hits":inc.hits]
    if let u = out.offsetMS, let v = inc.offsetMS {
      data["gap_ms"] = v-u
    } else { data["status"] = "Too few clear repeating attacks. Try a longer or different passage." }
    return data
  }
}
