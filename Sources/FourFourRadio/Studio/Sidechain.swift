import Foundation

/// Passage sources are physical channels. In a two-record overlap the source
/// number is a role, since the lead can move to a different physical channel.
struct Duck: Codable, Sendable, Equatable {
  let source: Int
  var band: String?
  var depth_db, threshold_db, attack_ms, hold_ms, release_ms: Float?

  var object: Object {
    var row: Object = ["source":source]
    row["band"] = band
    row["depth_db"] = depth_db
    row["threshold_db"] = threshold_db
    row["attack_ms"] = attack_ms
    row["hold_ms"] = hold_ms
    row["release_ms"] = release_ms
    return row
  }

  static func schema(pair: Bool) -> Object {
    func range(_ a: Double, _ b: Double) -> Object { ["type":"number","minimum":a,"maximum":b] }
    return ["type":"object","additionalProperties":false,"required":["source"],
      "description":pair ? "Trigger 1 outgoing, 2 incoming, 3 loop." : "Trigger from a different channel 1–5.",
      "properties":["source":["type":"integer","minimum":1,"maximum":pair ? 3 : 5] as Object,
        "band":["type":"string","enum":["kick","full"]] as Object,
        "depth_db":range(0,18),"threshold_db":range(-60,-6),"attack_ms":range(1,100),
        "hold_ms":range(0,1000),"release_ms":range(20,2000)] as Object]
  }

  func validate(available: Set<Int>) throws {
    guard available.contains(source), ["kick","full"].contains(band ?? "kick"),
          (0...18).contains(depth_db ?? 3), (-60 ... -6).contains(threshold_db ?? -32),
          (1...100).contains(attack_ms ?? 4), (0...1000).contains(hold_ms ?? 25),
          (20...2000).contains(release_ms ?? 180) else {
      throw PlayerIssue("Choose a different, overlapping duck source. Use kick or full, depth_db 0–18, threshold_db −60…−6, attack_ms 1–100, hold_ms 0–1000 and release_ms 20–2000.")
    }
  }
}

/// Each target has its own detector. The key is always taken before ducking,
/// so reciprocal routing cannot create a feedback loop or depend on deck order.
final class Sidechain {
  typealias Stereo = SIMD2<Float>
  let source: Int
  private let kick: Bool
  private let threshold, range, attack, release: Float
  private let hold: Int
  private var remain = 0
  private var low = Stereo.zero, sub = Stereo.zero
  private var background: Float = 0
  private var envelope: Float = 0
  private var target: Float = 0
  private(set) var gain: Float = 1
  private static func coefficient(_ hz: Float) -> Float { 1-exp(-2 * .pi * hz / Float(MixDeck.hz)) }
  private static let lp = coefficient(155), hp = coefficient(35)
  private static let floorRate = coefficient(2)

  init(_ d: Duck) {
    source = d.source
    kick = d.band != "full"
    threshold = pow(10,(d.threshold_db ?? -32)/20)
    range = 1-pow(10,-(d.depth_db ?? 3)/20)
    func speed(_ ms: Float) -> Float { 1-exp(-3000/(ms*Float(MixDeck.hz))) }
    attack = speed(d.attack_ms ?? 4)
    release = speed(d.release_ms ?? 180)
    hold = Int((d.hold_ms ?? (kick ? 25 : 110))*Float(MixDeck.hz)/1000)
  }

  func follow(_ key: Stereo) -> Float {
    var input = key
    if kick {
      low += (input-low)*Self.lp
      sub += (low-sub)*Self.hp
      input = low-sub
    }
    let level = max(abs(input.x),abs(input.y))
    // Reject steady bass after its attack. A full-band key instead holds
    // through sustained vocals and across brief spaces between syllables.
    if kick { background += (level-background)*Self.floorRate }
    let floor = max(threshold,background*2.1)
    let amount = max(0,min(1,(level-floor)/floor))
    if amount > 0 && (amount >= target || remain == 0) {
      target = amount
      remain = hold
    } else if remain > 0 { remain -= 1 }
    else { target = amount }
    envelope += (target-envelope)*(target > envelope ? attack : release)
    gain = 1-range*envelope
    return gain
  }
}
