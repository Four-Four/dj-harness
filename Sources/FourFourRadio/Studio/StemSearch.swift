// SPDX-License-Identifier: MIT
import Foundation

extension Director {
  var layerSourcesTool: Object {
    tool("layer_sources","Find tools and samples or inspect known ids for cached versions. With stem, search ready full-track separations for active phrases of that part. Optional bpm is the target within ±6%. Supply one id in ids for up to three different cues. Page with next_offset. No separation or upload.",
      ["query":["type":"string"],"bpm":["type":"number"],
       "ids":["type":"array","items":["type":"string"],"maxItems":12] as Object,
       "stem":["type":"string","enum":StemSet.bs.model.parts] as Object,
       "bars":["type":"integer","enum":[1,2,4,8,16]] as Object,
       "genre":["type":"string"],"key":["type":"string"],
       "offset":["type":"integer","minimum":0] as Object,
       "limit":["type":"integer","minimum":1,"maximum":12] as Object],[])
  }
}

struct StemSearch: Decodable {
  let stem: String
  let query, genre, key: String?
  let bpm: Double?
  let ids: [String]?
  let bars, limit, offset: Int?

  static func parse(_ args: Object, known: (String) -> Bool) throws -> Self {
    guard let q = try? JSONDecoder().decode(Self.self,from:JSONSerialization.data(withJSONObject:args)),
          StemSet.bs.model.parts.contains(q.stem), [1,2,4,8,16].contains(q.bars ?? 2),
          (1...12).contains(q.limit ?? 6), (q.offset ?? 0) >= 0,
          q.bpm.map({ (20...400).contains($0) }) ?? true else {
      throw PlayerIssue("Choose a full-set stem, 1, 2, 4, 8 or 16 bars, an optional target BPM and a page of 1–12 tracks.")
    }
    if let ids = q.ids {
      guard (1...12).contains(ids.count), Set(ids).count == ids.count, ids.allSatisfy(known) else {
        throw PlayerIssue("Use 1–12 distinct known IDs or omit ids to search ready stems.")
      }
    }
    return q
  }

  func search(_ library: Catalog, active: [String:Song], cache: URL?) throws -> Object {
    let index = library.passageIndex, ready = index.prepared
    let scope = ids ?? ready.compactMap { $0.value.contains(stem) ? $0.key : nil }
    let words = librarySearchText(query ?? "").split(separator:" ")
    var tracks = [Song]()
    for id in scope {
      guard let song = active[id] ?? library.byID[id],
            genre.map({ song.genre.localizedCaseInsensitiveContains($0) }) ?? true,
            key.map({ $0.lowercased() == song.key.lowercased() }) ?? true else { continue }
      if let bpm, let tempo = song.bpm, tempo > 0, !(0.94...1.06).contains(bpm/tempo) { continue }
      if !words.isEmpty {
        let text = librarySearchText(song.artist+" "+song.title)
        guard words.allSatisfy({ text.contains($0) }) else { continue }
      }
      tracks.append(song)
    }
    tracks.sort { a,b in
      if let bpm {
        let x = abs((a.bpm ?? 0)-bpm), y = abs((b.bpm ?? 0)-bpm)
        if x != y { return x < y }
      }
      return a.id < b.id
    }

    let start = min(offset ?? 0,tracks.count)
    let page = tracks.dropFirst(start).prefix(limit ?? (ids == nil ? 6 : 12))
    let width = bars ?? 2
    var results = [Object](), skipped = [String:Int]()
    for song in page {
      try Task.checkCancellation()
      guard PassageIndex.local(song.url) else { skipped["not_local",default:0] += 1; continue }
      let files = RadioStems.available(song.url)
      index.updateStems(song.id,files:files)
      guard let url = files[stem], let method = RadioStems.method(files) else {
        skipped["unavailable",default:0] += 1
        continue
      }
      let handle = RadioStems.handle(files)
      do {
        let levels = try StemEnvelope.measure(url,cache:cache,protected:song.mixIntent.protected)
        try RadioSample.checkAlignment(levels.length,with:song.url)
        let phrases = try levels.phrases(song,bars:width,bpm:bpm,count:ids?.count == 1 ? 3 : 1)
        if phrases.isEmpty { skipped["no_active_window",default:0] += 1 }
        for p in phrases {
          var row = song.djSummary
          row["stem"] = stem
          row["stem_set"] = handle
          row["separator"] = method
          row["cue_seconds"] = p.start
          row["end_seconds"] = p.end
          row["timing"] = p.grid ? "grid" : "estimated BPM"
          if let bpm {
            row["speed_percent"] = RegionMap.rounded(((p.end-p.start)*bpm/(240*Double(width))-1)*100)
          }
          row["first_active_s"] = RegionMap.rounded(p.first)
          row["active_percent"] = p.active
          row["rms_dbfs"] = p.db
          row["quiet_in"] = p.quietIn
          row["quiet_out"] = p.quietOut
          row["layer_only"] = library.material[song.id]?.rawValue
          results.append(row)
        }
      } catch {
        try Task.checkCancellation()
        skipped["unreadable_or_misaligned",default:0] += 1
      }
    }
    var report: Object = ["sources":results,"bars":width,"tracks_checked":page.count,
      "candidate_tracks":tracks.count,"indexed_with_stems":index.prepared.count,
      "evidence":"Local levels in the separated channel. Times are absolute. Quiet edges estimate gaps. With target BPM the grid check uses deck tolerances. Estimated BPM cues lack beat verification. Check bleed and phrasing."]
    if !skipped.isEmpty { report["skipped"] = skipped }
    if start+page.count < tracks.count { report["next_offset"] = start+page.count }
    return report
  }
}
