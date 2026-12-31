import Foundation

/// Session-only snapshots. Retain membership, never metadata, eligibility or
/// permission to use a recording. Every lookup runs today's filters again.
final class DJSearchSets: @unchecked Sendable {
  private let lock = NSLock()
  private var sets = [String:Set<String>]()
  private var order = [String]()

  var counts: [String:Int] { lock.withLock { sets.mapValues(\.count) } }

  static let toolHelp = """
    list_tracks and search_library can save_as a short name (all matches before paging, replaces that name). count_only skips rows. within intersects named sets, without subtracts sets. Use only_ids for details on a shortlist. Filters and eligibility still apply. The last 64 saved searches last until a new chat, library reload or restart.
    """

  static var fields: Object {
    let strings: Object = ["type":"array","items":["type":"string"]]
    return ["save_as":["type":"string","maxLength":64] as Object,"within":strings,"without":strings,
            "only_ids":strings,"count_only":["type":"boolean"]]
  }

  // One request owns its accumulator. Commit only after the entire scan.
  final class Query {
    let name: String?
    let countOnly: Bool
    private let included: Set<String>?
    private let omitted: Set<String>
    fileprivate var matches = Set<String>()
    fileprivate init(name: String?, countOnly: Bool, included: Set<String>?, omitted: Set<String>) {
      self.name = name
      self.countOnly = countOnly
      self.included = included
      self.omitted = omitted
    }
    func includes(_ id: String) -> Bool {
      (included?.contains(id) ?? true) && !omitted.contains(id)
    }
    func matched(_ id: String) {
      if name != nil { matches.insert(id) }
    }
  }

  func query(_ args: Object) throws -> Query? {
    guard args["save_as"] != nil || args["within"] != nil || args["without"] != nil || args["only_ids"] != nil || args["count_only"] != nil else { return nil }
    let name = args["save_as"] as? String
    guard args["save_as"] == nil || (name?.trimmingCharacters(in:.whitespacesAndNewlines).nonempty != nil && (name?.count ?? 0) <= 64),
          args["count_only"] == nil || args["count_only"] is Bool else {
      throw PlayerIssue("Use a short nonempty search name and a boolean count_only.")
    }
    func strings(_ key: String) throws -> [String]? {
      guard let raw = args[key] else { return nil }
      guard let values = raw as? [String], values.allSatisfy({ $0.trimmingCharacters(in:.whitespacesAndNewlines).nonempty != nil }) else {
        throw PlayerIssue("Supply \(key) as an array of strings.")
      }
      return values
    }
    let within = try strings("within") ?? [], without = try strings("without") ?? []
    var included = try strings("only_ids").map { Set($0) }
    var omitted = Set<String>()
    let snapshot = lock.withLock { sets }
    func lookup(_ key: String) throws -> Set<String> {
      guard let ids = snapshot[key] else { throw PlayerIssue("Unknown saved search \(key). Run the search again.") }
      return ids
    }
    for key in within {
      let ids = try lookup(key)
      included = included?.intersection(ids) ?? ids
    }
    for key in without { omitted.formUnion(try lookup(key)) }
    return Query(name:name,countOnly:args["count_only"] as? Bool == true,included:included,omitted:omitted)
  }

  func save(_ query: Query?, into result: inout Object) {
    guard let query, let name = query.name else { return }
    lock.withLock {
      order.removeAll { $0 == name }
      order.append(name)
      sets[name] = query.matches
      result["saved_as"] = name
      if order.count > 64 {
        let removed = order.removeFirst()
        sets.removeValue(forKey:removed)
        result["expired_search"] = removed
      }
    }
  }
}
