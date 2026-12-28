import Foundation

/// One DJ turn. Keep the original results available locally. The normal path
/// preserves all fields and order, including unknown measurements.
struct ToolDelivery {
  private var deck: Object?
  private struct Report {
    let sequence: Int, tool: String, original: String
  }
  private var reports: [Report] = []
  private var contextStart = 0

  // A handoff discards the transcript. Keep numbered reports readable,
  // but never refer the next context to text it cannot see.
  mutating func newContext() {
    deck = nil
    contextStart = sequence
  }
  private var sequence = 0
  private var stored = 0
  private let capacity = 2_000_000

  func read(_ args: Object) -> String {
    guard let number = args["result"] as? Int,
          let entry = reports.first(where:{ $0.sequence == number }) else {
      return "Result unavailable. Repeat the original tool to refresh."
    }
    return entry.original
  }

  mutating func compact(_ name: String, _ raw: String, args: Object) -> String {
    // These are read-only reports. The tool has already executed again.
    // Reuse only a byte-for-byte match that was given a visible result ID.
    let reusable = ["inspect_region","find_passages","layer_sources"].contains(name)
      || (name == "sample_bank" && (args["groove_key"] != nil || args["check_key"] != nil))
      || (name == "groovebox" && args.count == 1 && args["based_on"] != nil)
    if raw.utf8.count > 600, reusable,
       let prior = reports.last(where:{
         $0.sequence > contextStart && $0.tool == name && $0.original.utf8.elementsEqual(raw.utf8)
       }) {
      return #"{"identical_to_local_result":\#(prior.sequence)}"#
    }
    let status = name == "deck_status" && args["compact"] as? Bool != true
    guard status || raw.utf8.count > 600,
          let fields = Self.tables[name],
          let original = try? JSONSerialization.jsonObject(with:Data(raw.utf8)) as? Object
    else { return raw }
    var result = original
    if status {
      defer { deck = original }
      if let previous = deck {
        var omitted = [String]()
        for (key,value) in original {
          guard let before = previous[key], let v = value as? NSObject, v.isEqual(before) else { continue }
          if ["scheduled","rendering","rendering_parts","recent","order"].contains(key) {
            result.removeValue(forKey:key)
            omitted.append(key)
          }
        }
        if !omitted.isEmpty { result["unchanged_since_previous_full_status"] = omitted.sorted() }
      }
    }
    for key in fields {
      guard let rows = result[key] as? [Object], rows.count >= 3 else { continue }
      let names = Set(rows.flatMap(\.keys)).sorted()
      guard names.count <= 40 else { continue }
      // Do not conflate absent and explicit null fields.
      let sparse = rows.contains { $0.count != names.count }
      if sparse && rows.contains(where:{ $0.values.contains(where:{ $0 is NSNull }) }) { continue }
      let matrix = rows.map { row in names.map { row[$0] ?? NSNull() } }
      result[key] = ["columns":names,"rows":matrix]
    }
    guard raw.utf8.count <= capacity else { return raw }
    result["local_result"] = sequence+1
    guard let text = try? Director.json(result), text.utf8.count+80 < raw.utf8.count else { return raw }
    while stored + raw.utf8.count > capacity || reports.count >= 48 {
      stored -= reports.removeFirst().original.utf8.count
    }
    sequence += 1
    reports.append(Report(sequence:sequence,tool:name,original:raw))
    stored += raw.utf8.count
    return text
  }

  private static let tables: [String:[String]] = [
    "inspect_region":["windows","changes","loop_candidates","bars"],
    "find_passages":["rows"], "deck_status":[],
    "compose_passage":["parts","changed_parts","handoff_checks","layer_checks","tuning_checks"],
    "layer_sources":["tracks","sources"],"sample_bank":["samples","pads","slices","hits"],
    "review_performance":["changes","controls","recordings"], "groovebox":["patterns","kits","lanes","sounds","grooves"],
    "repertoire":["hits","items"],
    "compare_transitions":["variants"], "compare_stems":["in_order"]
  ]
}
