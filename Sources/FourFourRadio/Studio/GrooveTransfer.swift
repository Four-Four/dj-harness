// SPDX-License-Identifier: MIT
import Foundation

/// Resolve an audio reference to ordinary beat positions and velocities
/// before saving a lane. Only the destination sound is a playback source.
enum GrooveTransfer {
  struct Origin: Codable, Sendable, Equatable {
    let name: String
    let band: GrooveBand
    let detected: Int
  }

  struct Request: Decodable {
    let key, item: String?
    let band: GrooveBand?
    let bpm, gate: Double?
    let min_velocity: Float?

    init(_ raw: Object) throws {
      guard Set(raw.keys).isSubset(of:GrooveTransfer.fields.keys),
            !raw.values.contains(where:{ $0 is NSNull }),
            let decoded = try? JSONDecoder().decode(Self.self,from:JSONSerialization.data(withJSONObject:raw)),
            (decoded.key != nil) != (decoded.item != nil),
            decoded.item == nil || (decoded.bpm == nil && decoded.band == nil),
            (1.0/64...64).contains(decoded.gate ?? 1),
            (0...1).contains(decoded.min_velocity ?? 0) else {
        throw PlayerIssue("Give groove a sample key with optional band and source bpm, or a saved groove item. Gate is 1/64–64 beats. min_velocity is 0–1.")
      }
      self = decoded
    }
  }

  static var fields: Object {
    ["key":["type":"string","description":"Source pad key. For a cut in seconds include its bpm."],
     "item":["type":"string","description":"Saved groove item instead of key, band and bpm."],
     "band":GrooveBand.schema,
     "bpm":["type":"number","minimum":40,"maximum":300] as Object,
     "min_velocity":TransitionFX.unit,
     "gate":["type":"number","minimum":1.0/64,"maximum":64] as Object]
  }
  static var schema: Object {
    ["type":"object","properties":fields,"additionalProperties":false,
     "description":"Use timing and accents from a pad or saved groove instead of grid, order or hits. Omit weak hits below min_velocity. Gate in beats."]
  }

  // Scope measurements to the tool call. Multiple lanes may use the
  // same attacks with different gates, sounds and accent thresholds.
  struct Source: Hashable {
    let key: String
    let bpm: Double?
    let band: GrooveBand
  }

  static func apply(_ rhythm: GrooveMeasurement, name: String, request: Request,
                    lane: inout DrumLoop.Lane, beats: Int) throws {
    let span = lane.repeat_beats ?? rhythm.span
    guard (1...16).contains(beats), (0.25...Double(beats)).contains(span) else {
      throw PlayerIssue("Lane \(lane.name) needs a repeat of \(span) beats. Use a pattern long enough for the phrase or cut a shorter groove.")
    }
    var hits = try rhythm.selected(minimum:request.min_velocity ?? 0)
    guard !hits.isEmpty else {
      throw PlayerIssue("No clear attacks for \(lane.name). Try a different band, lower min_velocity or another source.")
    }
    // A saved rhythm can supply timing and velocity only, never effect,
    // note or playback controls. Check the wraparound as well as the gaps.
    hits = hits.map { .init(beat:$0.beat,velocity:$0.velocity,gate:request.gate) }
    guard let first = hits.first, let last = hits.last, last.beat < span else {
      throw PlayerIssue("Lane \(lane.name) has an attack after the chosen repeat. Lengthen it or recut the source.")
    }
    if hits.count > 1 && span-last.beat+first.beat < 1.0/64 {
      hits.remove(at:(last.velocity ?? 1) > (first.velocity ?? 1) ? 0 : hits.count-1)
    }
    lane.repeat_beats = span
    lane.hits = hits
    lane.borrowed = Origin(name:name,band:rhythm.band,detected:rhythm.detected)
    _ = try lane.pattern(beats:beats,swing:0)
  }
}

extension PassageStudio {
  func resolveGrooves(_ changes: [DrumLoop.Lane], raw: [Object], loop: DrumLoop,
                      library: Catalog, active: [String:Song]) async throws -> [DrumLoop.Lane] {
    guard changes.count == raw.count else { throw PlayerIssue("Check the pattern lanes.") }
    var cache = [GrooveTransfer.Source:GrooveMeasurement]()
    var result = changes
    for i in changes.indices {
      let lane = changes[i]
      if Set(raw[i].keys) == ["name","sound"], var old = loop.lanes.first(where:{ $0.name == lane.name }) {
        old.sound = lane.sound
        result[i] = old
        continue
      }
      guard let value = raw[i]["groove"] else { continue }
      guard let fields = value as? Object,
            Set(raw[i].keys).isSubset(of:["name","sound","groove","repeat_beats","gain","pan","choke"]) else {
        throw PlayerIssue("Give lane \(lane.name) one groove object in place of hits, order or grid.")
      }
      let q = try GrooveTransfer.Request(fields)
      let measurement: GrooveMeasurement, name: String
      if let key = q.key {
        let source = try await pad(key,library:library,active:active)
        let input = GrooveTransfer.Source(key:key,bpm:q.bpm,band:q.band ?? .full)
        name = source.cut.name
        if let previous = cache[input] { measurement = previous }
        else {
          measurement = try await Self.prepare { try source.measureGroove(bpm:q.bpm,band:input.band) }
          cache[input] = measurement
        }
      } else {
        let saved = try await Self.prepare { try Repertoire(library).read(q.item) }
        guard let groove = saved.storedGroove else {
          throw PlayerIssue("Choose a groove item from repertoire search.")
        }
        name = saved.name
        measurement = groove
      }
      try GrooveTransfer.apply(measurement,name:name,request:q,lane:&result[i],beats:loop.beats)
    }
    return result
  }
}
