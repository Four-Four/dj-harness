import Foundation

/// Part numbers refer to the draft, so separate pads on channel 5 can be
/// compared. Solo keeps the other parts driving their sidechains. Mute
/// removes the selected signals from the sidechains and shared sends too.
struct PartMonitor {
  let parts: Set<Int>
  let solo: Bool
  var field: String { solo ? "solo_parts" : "mute_parts" }
  func includes(_ index: Int) -> Bool { parts.contains(index+1) == solo }
  static let schema: Object = ["type":"array","minItems":1,"maxItems":24,
    "items":["type":"integer","minimum":1,"maximum":24] as Object]

  static func read(_ args: Object, count: Int) throws -> Self? {
    let solo = args["solo_parts"] != nil
    guard let input = args["solo_parts"] ?? args["mute_parts"] else { return nil }
    guard !solo || args["mute_parts"] == nil,
          let parts = try? JSONDecoder().decode([Int].self,from:JSONSerialization.data(withJSONObject:input,options:.fragmentsAllowed)),
          !parts.isEmpty, Set(parts).count == parts.count, parts.allSatisfy({ $0 > 0 && $0 <= count }),
          solo || parts.count < count else {
      throw PlayerIssue("Choose solo_parts or mute_parts. Use distinct 1-based part numbers and leave at least one part.")
    }
    return Self(parts:Set(parts),solo:solo)
  }
}

/// Match by lane name even when one lane expands to many source hits.
/// Monitoring affects only the rehearsal sum. All choke events still fire.
struct LaneMonitor: Sendable {
  let names: Set<String>
  let trackIDs: [String]
  static let schema: Object = ["type":"array","minItems":1,"maxItems":12,
    "items":["type":"string"],"description":"Pattern lane names for this check or preview only. Keep choke timing."]

  static func read(_ args: Object, loop: DrumLoop?) throws -> Self? {
    let solo = args["solo_lanes"] != nil
    guard let raw = args["solo_lanes"] ?? args["mute_lanes"] else { return nil }
    guard let loop, !solo || args["mute_lanes"] == nil,
          let input = raw as? [String], !input.isEmpty, input.count <= 12,
          Set(input).count == input.count, Set(input).isSubset(of:loop.lanes.map(\.name)),
          solo || input.count < loop.lanes.count else {
      throw PlayerIssue("Choose solo_lanes or mute_lanes with distinct pattern lane names. Leave a lane to check.")
    }
    let selected = loop.lanes.filter { input.contains($0.name) == solo }
    let sounds = Set(selected.filter { $0.gain != 0 }.map(\.sound))
    let ids = loop.sources.filter { sounds.contains($0.key) || sounds.contains($0.slice?.set ?? "") }.flatMap(\.trackIDs)
    return Self(names:Set(selected.map(\.name)),trackIDs:Set(ids).sorted())
  }
}

/// Measure half-second windows of the rendered parts, after faders, EQ and
/// ducking. A shared return cannot be assigned to one contributor. Exclude it.
/// This meter only exists on the private rehearsal renderer.
final class LayerReview {
  private let start, count: Int
  private let period: Double
  private let width = 24_000
  private let columns: Int
  private var low, high: [SIMD2<Float>]
  private var energy: [Float]

  init(start: Int, count: Int, period: Double, parts: Int) {
    self.start = start
    self.count = count
    self.period = period
    columns = parts
    low = .init(repeating:.zero,count:parts)
    high = low
    energy = .init(repeating:0,count:((count+width-1)/width)*parts)
  }

  func add(_ value: SIMD2<Float>, index: Int, frame: Int) {
    guard frame >= start, frame < start+count else { return }
    // Cascaded 250 Hz high-pass and 4 kHz low-pass at 48 kHz.
    low[index] += (value-low[index])*0.032195
    high[index] += (value-low[index]-high[index])*0.407615
    energy[((frame-start)/width)*columns+index] += (high[index]*high[index]).sum()
  }

  var report: Object {
    var busy = 0, best = [Int](), bestPower: Float = 0, peak = 0
    var levels = [Int]()
    for base in stride(from:0,to:energy.count,by:columns) {
      let power = energy[base..<(base+columns)]
      guard let maxPower = power.max(), maxPower > 0 else { continue }
      let n = base/columns
      let samples = Float(2*min(width,count-n*width))
      // Ignore very quiet parts and material over 12 dB behind the loudest.
      let group = power.indices.filter { energy[$0] >= max(0.0001*samples,maxPower*0.063096) }
      if group.count >= 3 { busy += 1 }
      let total = group.reduce(Float.zero) { $0 + energy[$1] }
      if group.count > best.count || (group.count == best.count && total > bestPower) {
        bestPower = total
        best = group.map { $0-base+1 }
        peak = n
        levels = group.map { Int((10*log10(energy[$0]/samples)).rounded()) }
      }
    }
    var result: Object = ["parts":best,"rms_dbfs":levels,"three_or_more_seconds":Double(busy)*0.5]
    if !best.isEmpty { result["at_beat"] = RegionMap.rounded(Double(start+peak*width)/period) }
    if busy >= 2 { result["check"] = "Several prominent midrange parts. Compare this beat with one muted." }
    return result
  }
}
