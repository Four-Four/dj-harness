import Foundation
import RadioBackend

/// One performance of a record. Times are in the recording, even when the deck changes speed.
struct MixIntent: Sendable, Equatable {
  var enterAfter: Double?
  var playThrough: Double?
  var exitBefore: Double?
  var overlapBars: Int?
  var arrangement: MixArrangement?
  var fx: [TransitionFX] = []
  var protected: [Range<Double>] = []

  var earliestExit: Double { max(playThrough ?? 0, protected.map(\.upperBound).max() ?? 0) }
  var latestArrival: Double { min(protected.map(\.lowerBound).min() ?? .infinity, playThrough ?? .infinity,
                                 exitBefore ?? .infinity) }

  func permitsSample(from start: Double, to end: Double) -> Bool {
    start >= (enterAfter ?? 0) && end > start && end <= (exitBefore ?? .infinity)
      && !protected.contains { $0.overlaps(start..<end) }
  }

  func speechRoom(at position: Double, rate: Double) -> Double {
    var seconds = Double.infinity
    for range in protected where range.upperBound > position {
      seconds = min(seconds, max(0, range.lowerBound - position) / max(1, rate))
    }
    return seconds
  }

  func window(into next: Self) -> RadioMixPlacement.Window {
    .init(earliestExit: earliestExit, latestFinish: exitBefore ?? .infinity,
          earliestEntry: next.enterAfter ?? 0, latestArrival: next.latestArrival, preferredBars: overlapBars)
  }

  static var schema: Object { directions(includingFX:true) }
  // Placement previews only calculate cues. Auditions expose their own
  // top-level FX lanes (including the optional third deck).
  static func directions(includingFX: Bool) -> Object {
    let seconds: Object = ["type": "number", "minimum": 0]
    let passage: Object = ["type": "object", "additionalProperties": false,
      "properties": ["start": seconds, "end": seconds], "required": ["start","end"]]
    var props: Object = [
      "id": ["type": "string"], "enter_after": seconds, "play_through": seconds, "exit_before": seconds,
      "arrangement": MixArrangement.schema,
      "preferred_overlap_bars": ["type": "integer", "enum": [16,32]] as Object,
      "protect": ["type": "array", "items": passage, "maxItems": 4] as Object,
    ]
    if includingFX { props["fx"] = TransitionFX.schema(loop:false) }
    return ["type": "array", "maxItems": DJTurn.maxTracks + 1,
      "description": "Optional per-record directions in original track seconds. Enter at or after enter_after. Start mixing OUT after play_through and finish by exit_before. preferred_overlap_bars is for this record's exit. Protect passages from overlap and speech. An ID alone clears its directions.",
      "items": ["type": "object", "additionalProperties": false, "properties": props, "required": ["id"]] as Object]
  }

  static func parse(_ raw: Any?, allowed: [String: Song], playing: String? = nil,
                    position: Double = 0) throws -> [String: Self] {
    guard let raw else { return [:] }
    guard let rows = raw as? [Object], rows.count <= DJTurn.maxTracks + 1 else {
      throw PlayerIssue("Supply up to \(DJTurn.maxTracks + 1) mix_intents.")
    }
    var result: [String: Self] = [:]
    for row in rows {
      guard let id = row["id"] as? String, let song = allowed[id], result[id] == nil else {
        throw PlayerIssue("Use one mix_intents entry per playing, queued or selected ID.")
      }
      let duration = song.duration > 0 ? song.duration : 86_400
      func time(_ key: String, in values: Object) throws -> Double? {
        guard let raw = values[key] else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, (0...duration).contains(number.doubleValue) else {
          throw PlayerIssue("Check \(key) for \(id). Use seconds within the recording.")
        }
        return number.doubleValue
      }
      var value = try Self(enterAfter: time("enter_after", in: row), playThrough: time("play_through", in: row),
                           exitBefore: time("exit_before", in: row))
      if let raw = row["arrangement"] {
        guard let text = raw as? String, let style = MixArrangement(rawValue:text) else {
          throw PlayerIssue("Unknown exit arrangement.")
        }
        value.arrangement = style
      }
      if let raw = row["fx"] { value.fx = try TransitionFX.parse(raw,loop:false) }
      if let bars = row["preferred_overlap_bars"] {
        guard let count = bars as? Int, [16,32].contains(count) else {
          throw PlayerIssue("Use 16 or 32 preferred_overlap_bars.")
        }
        value.overlapBars = count
      }
      if let passages = row["protect"] {
        guard let intervals = passages as? [Object], intervals.count <= 4 else {
          throw PlayerIssue("Use at most four protected passages per track.")
        }
        for interval in intervals {
          guard let a = try time("start", in: interval), let b = try time("end", in: interval), a < b else {
            throw PlayerIssue("Each protected passage needs start < end in seconds.")
          }
          value.protected.append(a..<b)
        }
      }
      let entry = value.enterAfter ?? 0, finish = value.exitBefore ?? duration
      guard entry < finish, entry <= value.latestArrival, value.earliestExit <= finish,
            value.exitBefore == nil || finish - value.earliestExit >= 0.02,
            (value.enterAfter == nil || entry <= duration - 1) else {
        throw PlayerIssue("Timing conflicts for \(id). Enter before protected passages and finish after them.")
      }
      if id == playing, let deadline = value.exitBefore, deadline <= position {
        throw PlayerIssue("The exit for \(id) has passed. Revise the timing.")
      }
      result[id] = value
    }
    return result
  }

  func object(id: String) -> Object {
    var data: Object = ["id":id]
    data["enter_after"] = enterAfter
    data["play_through"] = playThrough
    data["exit_before"] = exitBefore
    data["preferred_overlap_bars"] = overlapBars
    data["arrangement"] = arrangement?.rawValue
    if !fx.isEmpty { data["fx"] = fx.map(\.object) }
    if !protected.isEmpty { data["protect"] = protected.map { ["start":$0.lowerBound, "end":$0.upperBound] } }
    return data
  }

  func summary(for name: String) -> String {
    var parts: [String] = []
    if let enterAfter { parts.append("enter after " + radioTime(enterAfter)) }
    if let playThrough { parts.append("play through " + radioTime(playThrough)) }
    if let exitBefore { parts.append("finish by " + radioTime(exitBefore)) }
    if let arrangement { parts.append(arrangement.rawValue + " out") }
    if !fx.isEmpty { parts.append("FX on " + fx.map { $0.channel.rawValue }.joined(separator:" + ")) }
    if let overlapBars { parts.append("prefer \(overlapBars) bars out") }
    parts += protected.map { "protect " + radioTime($0.lowerBound) + "–" + radioTime($0.upperBound) }
    return name + " · " + (parts.isEmpty ? "clear timing" : parts.joined(separator: ", "))
  }
}
