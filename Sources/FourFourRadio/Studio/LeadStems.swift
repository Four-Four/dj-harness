// SPDX-License-Identifier: MIT
import Foundation
import RadioBackend

// Resolve cache information on the tool side, never on the audio producer.
// Reading the cache must not start separation or change a rehearsed source.
struct LeadStemSource: Sendable {
  let song: Song
  let deck: Int
  let part: Int?
  let selected: String?
  let passage: String?

  static func status(_ status: Object, library: Catalog, active: [String:Song]) -> [Self] {
    var scores = status["scheduled"] as? [Object] ?? []
    if let live = status["rendering"] as? Object { scores.insert(live,at:0) }
    var leads = [Self]()
    for score in scores {
      guard let parts = score["parts"] as? [Object] else { continue }
      for (index,row) in parts.enumerated() where row["lead_beat"] is Int {
        guard let id = row["id"] as? String, let deck = row["deck"] as? Int,
              let song = active[id] ?? library.byID[id] else { continue }
        leads.append(Self(song:song,deck:deck,part:index+1,selected:row["stem_set"] as? String,
                          passage:score["passage"] as? String))
      }
    }
    if let id = status["presented_id"] as? String, let deck = status["lead_deck"] as? Int,
       let song = active[id] ?? library.byID[id], !leads.contains(where:{ $0.song.id == id && $0.deck == deck }) {
      leads.insert(Self(song:song,deck:deck,part:nil,selected:nil,passage:nil),at:0)
    }
    return leads
  }
}

extension DeckPassage {
  var leadSources: [LeadStemSource] {
    leads.map { i in
      let clip = clips[i]
      return LeadStemSource(song:clip.song,deck:clip.part.deck,part:i+1,selected:clip.part.stem_set,passage:nil)
    }
  }
}

extension PassageStudio {
  func leadStems(_ leads: [LeadStemSource]) async throws -> [Object] {
    guard !leads.isEmpty else { return [] }
    let queue = await jobs?.queueForecast() ?? [:]
    return try await Self.prepare {
      var cache = [URL:Object]()
      return leads.map { lead in
        let url = lead.song.url
        if cache[url] == nil {
          var keys = StemSet.leadSets(url)
          let files = StemSeparationService.radioStems(for:url)
          var info: Object = [:]
          if StemLane.allCases.allSatisfy({ files[$0.rawValue] != nil }) {
            keys.append("original")
            info["original_method"] = RadioStems.method(files)
          }
          info["ready"] = !keys.isEmpty
          if !keys.isEmpty { info["sets"] = keys }
          cache[url] = info
        }
        var row = cache[url] ?? [:]
        row["deck"] = lead.deck
        row["part"] = lead.part
        row["id"] = lead.song.id
        row["passage"] = lead.passage
        row["using"] = lead.selected
        row["jobs"] = queue[lead.song.id]
        return row
      }
    }
  }
}
