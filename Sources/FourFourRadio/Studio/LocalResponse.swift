// SPDX-License-Identifier: MIT
import Foundation

/// A listener's DJ chooses whether to use any of these. The audio producer
/// never runs inference, opens files or allocates a replacement voice here.
struct LocalResponse: Codable, Sendable, Equatable {
  enum Condition: String, Codable, CaseIterable { case kick_conflict, drift, vocal_overlap, energy_drop }
  let condition: Condition
  let source: Int
  let gain: Float
  var normal_gain: Float?
  var lane: StemLane?
  var from_beat, until_beat, hold_beats, ramp_beats, threshold: Double?

  static var schema: Object {
    let n = ["type":"number"]
    return ["type":"object","additionalProperties":false,"required":["condition","source","gain"],
      "properties":["condition":["type":"string","enum":Condition.allCases.map(\.rawValue)] as Object,
        "source":["type":"integer","minimum":1,"maximum":4] as Object,
        "lane":["type":"string","enum":StemLane.allCases.map(\.rawValue)] as Object,
        "gain":TransitionFX.unit,"normal_gain":TransitionFX.unit,"from_beat":n,"until_beat":n,
        "hold_beats":n,"ramp_beats":n,"threshold":n] as Object,
      "description":"Optional local reaction on this part. Source = another deck. Gains multiply existing controls, normal_gain defaults to 1. Omit lane for whole part. Threshold is ms of recurring kick separation or relative drift, dBFS for vocal overlap or low source energy."]
  }
  func validate(_ part: PassageDraft.Part, all: [PassageDraft.Part]) throws {
    let a = from_beat ?? Double(part.start), b = until_beat ?? Double(part.end)
    let peers = all.filter { $0.deck == source && Double($0.start) < b && Double($0.end) > a }
    let timing = condition == .kick_conflict || condition == .drift
    guard (1...4).contains(source), source != part.deck, !peers.isEmpty,
          (0...1).contains(gain), (0...1).contains(normal_gain ?? 1),
          a >= Double(part.start), b <= Double(part.end), a < b,
          (0.025...16).contains(ramp_beats ?? 0.25), (0...64).contains(hold_beats ?? 1),
          threshold.map({ (timing ? 4.0...100.0 : -80.0 ... -3.0).contains($0) }) ?? true,
          lane == nil || (part.stem_moves?.isEmpty == false && part.stem == nil) else {
      throw PlayerIssue("Check response source, beat range, gains, threshold, 0.025–16 beat ramp and 0–64 beat hold. Lane control needs stem_moves.")
    }
    if condition == .vocal_overlap {
      func isolated(_ p: PassageDraft.Part) -> Bool { p.stem == "vocals" || p.stem_moves?.isEmpty == false }
      guard isolated(part), peers.allSatisfy(isolated) else {
        throw PlayerIssue("Vocal overlap requires isolated vocals or stem_moves on both parts.")
      }
    }
  }
}

/// Inputs are sampled every eight frames at 48 kHz. Compare low-band
/// attacks near successive beats, not arbitrary peaks of a sustained note.
struct DeckProbe {
  typealias Pair = SIMD2<Float>
  private var low = Pair.zero, broad = Pair.zero
  private var powers = SIMD4<Float>.zero
  private var baseline: Float = 0
  private(set) var lastBeat = -100
  private(set) var offset = 0.0
  private(set) var drift = 0.0
  private(set) var consecutive = 0
  private(set) var samples = 0
  private(set) var levels = SIMD4<Float>.zero
  var hasVocals = false
  private(set) var audibleVoice: Float = 0, voiceSum: Float = 0
  mutating func sample(_ x: Pair, vocal: Pair?, frame: Int, period: Double, vocalGain: Float = 1) {
    low += (x-low)*0.13
    broad += (x-broad)*0.88
    let y = broad-low, z = x-broad, v = vocal ?? .zero
    if vocal != nil {
      hasVocals = true
      voiceSum += (v*v).sum()*vocalGain*vocalGain
    }
    powers += SIMD4((low*low).sum(),(y*y).sum(),(z*z).sum(),(v*v).sum())
    samples += 1
    if samples % 24 != 0 { return }
    audibleVoice += (voiceSum/48-audibleVoice)*0.08
    voiceSum = 0
    let power = powers/48
    powers = .zero
    levels += (power-levels)*0.08
    let beat = Int((Double(frame)/period).rounded())
    let delta = (Double(frame)-Double(beat)*period)/48
    if beat != lastBeat, abs(delta) < 110, power.x > max(0.0002,baseline*4) {
      if beat == lastBeat+1 {
        consecutive += 1
        drift = delta-offset
      } else {
        consecutive = 1
        drift = 0
      }
      lastBeat = beat
      offset = delta
    }
    baseline += (power.x-baseline)*0.14
  }
  func report(_ channel: Int, reacting: Bool, beat: Double) -> DeckReading {
    let valid = abs(Double(lastBeat)-beat) <= 1
    return DeckReading(deck:channel, low:Self.db(levels.x), mid:Self.db(levels.y), high:Self.db(levels.z),
      vocal:hasVocals ? Self.db(audibleVoice) : nil, attack_ms:valid ? Int(offset.rounded()) : nil,
      drift_ms:valid && consecutive >= 2 ? Int(drift.rounded()) : nil, reacting:reacting)
  }
  static func db(_ p: Float) -> Int { Int((10*log10(max(1e-10,p.isFinite ? p : 0))).rounded()) }
}

struct DeckReading: Codable, Sendable {
  let deck, low, mid, high: Int
  let vocal, attack_ms, drift_ms: Int?
  let reacting: Bool
}

struct Reaction {
  let rule: LocalResponse
  private(set) var gain: Float
  private(set) var active = false
  private var holdUntil = -1.0
  private var checked = -100, matches = 0
  private let step: Float
  private let power: Float
  init(_ rule: LocalResponse, period: Double) {
    self.rule = rule
    gain = rule.normal_gain ?? 1
    step = abs(rule.gain-gain)/Float(max(1,period*(rule.ramp_beats ?? 0.25)))
    power = rule.condition == .energy_drop || rule.condition == .vocal_overlap
      ? Float(pow(10,(rule.threshold ?? (rule.condition == .energy_drop ? -27 : -36))/10)) : 0
  }
  mutating func check(_ own: DeckProbe, source: DeckProbe?, beat: Double) {
    guard beat >= (rule.from_beat ?? 0), beat < (rule.until_beat ?? .infinity) else {
      active = false
      return
    }
    var hit = false
    if let source, source.samples >= 480 {
      switch rule.condition {
      case .energy_drop:
        hit = source.levels.x+source.levels.y+source.levels.z < power
      case .vocal_overlap:
        hit = source.hasVocals && own.hasVocals && min(own.levels.w,source.audibleVoice) >= power
      case .kick_conflict,.drift:
        if own.lastBeat == source.lastBeat, own.lastBeat >= 0, checked != own.lastBeat,
           abs(beat-Double(own.lastBeat)) < 0.4 {
          let delta = rule.condition == .drift ? abs(own.drift-source.drift) : abs(own.offset-source.offset)
          let threshold = rule.threshold ?? (rule.condition == .drift ? 8 : 20)
          if checked+1 != own.lastBeat { matches = 0 }
          checked = own.lastBeat
          matches = delta >= threshold ? matches+1 : 0
          hit = matches >= 2
        }
      }
    }
    if hit { holdUntil = beat + (rule.hold_beats ?? 2) }
    active = hit || beat < holdUntil
  }
  mutating func tick() -> Float {
    let target = active ? rule.gain : (rule.normal_gain ?? 1)
    gain += min(step,max(-step,target-gain))
    return gain
  }
}
