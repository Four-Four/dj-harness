// SPDX-License-Identifier: MIT
import Foundation

/// Timing is musical (beats relative to the passage), not wall time.
/// Remapping a source always resolves its grid, rate, stems and cue afresh.
struct TechniqueBinding: Decodable {
  let part: Int
  let id, stem_set, sample_key: String?
  let cue_seconds: Double?
  let bar_offset: Int?
  static var schema: Object {
    let fields: Object = ["part":["type":"integer","minimum":1,"maximum":24] as Object,
      "id":["type":"string"],"cue_seconds":["type":"number"],"stem_set":["type":"string"],
      "bar_offset":["type":"integer"],"sample_key":["type":"string"]]
    return ["type":"array","minItems":1,"maxItems":24,"items":["type":"object","properties":fields,
      "required":["part"],"additionalProperties":false] as Object]
  }

  static func apply(_ raw: Any?, draft: PassageDraft, songs: [String:Song]) throws -> PassageDraft {
    guard let rows = raw as? [Object], (1...24).contains(rows.count),
          let bindings = try? JSONDecoder().decode([Self].self,from:JSONSerialization.data(withJSONObject:rows)),
          Set(bindings.map(\.part)).count == bindings.count else { throw PlayerIssue("Bind distinct numbered parts.") }
    var out = draft
    for b in bindings {
      guard (1...draft.parts.count).contains(b.part) else { throw PlayerIssue("Unknown technique part.") }
      let i = b.part-1
      if let key = b.sample_key {
        guard var pattern = out.parts[i].sampler, b.id == nil, b.bar_offset == nil,
              b.cue_seconds == nil, b.stem_set == nil else { throw PlayerIssue("Bind a sampler part with sample_key alone.") }
        pattern.key = key
        out.parts[i].sampler = pattern
        continue
      }
      guard out.parts[i].sampler == nil, let id = b.id, let song = songs[id],
            let cue = b.cue_seconds, (0...86400).contains(cue) else { throw PlayerIssue("Supply a known track and cue_seconds for each new source.") }
      var time = cue
      if let bars = b.bar_offset {
        let grid = try MixDeck(song).beats
        guard (-512...512).contains(bars),
              let nearest = grid.indices.min(by:{ abs(grid[$0].time-cue)<abs(grid[$1].time-cue) }),
              abs(grid[nearest].time-cue)<0.85, grid.indices.contains(nearest+4*bars) else {
          throw PlayerIssue("The bar offset is outside this track's beat grid.")
        }
        time = grid[nearest+4*bars].time
      }
      out.parts[i].id = id
      out.parts[i].cue_seconds = time
      out.parts[i].advance_ms = nil
      out.parts[i].stem_set = b.stem_set
      for j in out.parts.indices where out.parts[j].answer?.source == out.parts[i].deck {
        out.parts[j].answer?.stem_set = nil
      }
    }
    return out
  }
}

extension PassageStudio {
  func adapt(_ item: String, bindings: Any?, library: Catalog, active: [String:Song],
             known: (String)->Bool) async throws -> DeckPassage {
    let repo = try Repertoire(library)
    let original = try await Self.prepare { try repo.read(item) }
    guard let draft = original.draft else { throw PlayerIssue("Choose a passage from repertoire.") }
    var songs = active
    for id in original.files.keys { songs[id] = active[id] ?? library.byID[id] }
    for row in bindings as? [Object] ?? [] {
      if let id = row["id"] as? String {
        guard known(id) || sources.contains(id) else { throw PlayerIssue("Search for each replacement track first.") }
        songs[id] = active[id] ?? library.byID[id]
      }
    }
    let changed = try await Self.prepare { try TechniqueBinding.apply(bindings,draft:draft,songs:songs) }
    let keep = Set(changed.parts.compactMap { $0.sampler?.key })
    let restored = try await Self.prepare { try repo.restore(original,songs:songs,only:keep,
      retain:Set(changed.parts.filter { $0.sampler == nil }.map(\.id))) }
    for (key,pad) in restored { pads[key] = pad }
    sources.formUnion(original.files.keys)
    guard var raw = try JSONSerialization.jsonObject(with:JSONEncoder().encode(changed)) as? Object,
          var rows = raw["parts"] as? [Object] else { throw PlayerIssue("Invalid arrangement.") }
    for i in rows.indices where changed.parts[i].sampler != nil {
      for key in ["id","cue_seconds","stem","stem_set"] { rows[i].removeValue(forKey:key) }
    }
    raw["parts"] = rows
    return try await compose(raw,library:library,active:active,known:known)
  }
}
