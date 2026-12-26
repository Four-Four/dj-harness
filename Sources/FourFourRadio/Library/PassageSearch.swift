import Foundation

extension Director {
  var findPassagesTool: Object {
    tool("find_passages","Search the local index for 2, 4, 8 or 16 bars. Best matching window per record. percussion favours attacks with little bass. isolated_vocal requires voice evidence and sparse accompaniment. chord is a tentative triad quality. rhythm compares two-bar attacks with reference_id at reference_seconds. Inspect or listen to verify. Partial coverage while indexing.",
         ["kind":["type":"string","enum":PassageIndex.Kind.allCases.map(\.rawValue)] as Object,
          "bars":["type":"integer","enum":[2,4,8,16]] as Object,
          "chord":["type":"string","enum":["minor","major"]] as Object,
          "voice":["type":"string","enum":["present","absent"]] as Object,
          "reference_id":["type":"string"],"reference_seconds":["type":"number"],
          "genre":["type":"string"],"key":["type":"string"],"min_bpm":["type":"number"],"max_bpm":["type":"number"],
          "limit":["type":"integer","minimum":1,"maximum":20] as Object,"offset":["type":"integer","minimum":0] as Object],["kind"])
  }
}

extension PassageIndex {
  enum Kind: String, CaseIterable, Decodable { case percussion, sustained, isolated_vocal, build, rhythm, any }
  private struct Request: Decodable {
    let kind: Kind
    var bars, limit, offset: Int?
    var voice, chord, reference_id, genre, key: String?
    var reference_seconds, min_bpm, max_bpm: Double?
  }

  func search(_ args: Object, in library: Catalog, excluding: Set<String> = [], includeLayers: Bool = false) throws -> Object {
    guard let q = try? JSONDecoder().decode(Request.self,from:JSONSerialization.data(withJSONObject:args)),
          [2,4,8,16].contains(q.bars ?? 4), (1...20).contains(q.limit ?? 10), (q.offset ?? 0) >= 0,
          [nil,"present","absent"].contains(q.voice), [nil,"minor","major"].contains(q.chord) else {
      throw PlayerIssue("Check passage type, filters, bar count and page size.")
    }
    let table = records, width = (q.bars ?? 4)/2, material = library.material
    var reference: UInt32?
    if q.kind == .rhythm || q.reference_id != nil {
      let t = Float(q.reference_seconds ?? 0)
      guard let id = q.reference_id, let record = table[id], t >= 0,
            let pattern = record.rows.first(where:{ $0.start <= t && t < $0.end || t == 0 }),
            pattern.attacks != 0 else { throw PlayerIssue("Choose an indexed reference_id and a time with attacks.") }
      reference = pattern.attacks
    }
    struct Match {
      var song: Song, first: Int, score: Float
      var low, rise, voice: Float
      var triad: Int?
    }
    var matches = [Match]()
    for song in library.songs {
      try Task.checkCancellation()
      guard !excluding.contains(song.id), includeLayers || material[song.id] == nil,
            let rows = table[song.id]?.rows, rows.count >= width,
            q.genre.map({ song.genre.localizedCaseInsensitiveContains($0) }) ?? true,
            q.key.map({ song.key.lowercased() == $0.lowercased() }) ?? true,
            q.min_bpm.map({ (song.bpm ?? 0) >= $0 }) ?? true,
            q.max_bpm.map({ (song.bpm ?? 1000) <= $0 }) ?? true else { continue }
      var best: Match?
      for i in 0...rows.count-width {
        let span = rows[i..<i+width], first = rows[i], last = rows[i+width-1]
        guard span.allSatisfy({ $0.level > -55 }) else { continue }
        let n = Float(width)
        let v: Float = span.contains(where:{ $0.voice < 0 }) ? -1 : span.reduce(0) { $0+$1.voice }/n
        if q.voice == "absent" && (v < 0 || v > 0.02) || q.voice == "present" && v < 0.2 { continue }
        let triad = Int(first.triad)
        let candidate = (0..<24).contains(triad) && span.allSatisfy { $0.confidence >= 0.28 && Int($0.triad) == triad }
        if let chord = q.chord, !candidate || (chord == "minor") != (triad < 12) { continue }
        let low = span.reduce(Float.zero) { $0+$1.low }/n
        let rise = last.level-first.level+(first.rise+last.rise)*0.5
        let hits = Float(span.reduce(0) { $0+$1.attacks.nonzeroBitCount })/n
        let sustain = span.reduce(Float.zero) { $0+$1.sustain }/n
        var score: Float
        switch q.kind {
        case .percussion:
          guard hits >= 4, low < -12 else { continue }
          score = hits/16+min(40,-low)/40-max(0,v)
        case .sustained:
          guard sustain >= 0.35 else { continue }
          score = sustain+first.confidence
        case .isolated_vocal:
          guard v >= 0.5, low < -12, hits < 6 else { continue }
          score = v+min(40,-low)/40-hits/10
        case .build:
          guard rise >= 3 else { continue }
          score = rise/15+min(1,hits/16)
        case .rhythm, .any: score = 0
        }
        if let reference {
          guard first.attacks & reference != 0 else { continue }
          score += Float((first.attacks & reference).nonzeroBitCount)/Float((first.attacks | reference).nonzeroBitCount)
        }
        if best == nil || score > best!.score {
          best = Match(song:song,first:i,score:score,low:low,rise:rise,voice:v,triad:candidate ? triad : nil)
        }
      }
      if let best { matches.append(best) }
    }
    matches.sort { $0.score == $1.score ? $0.song.id < $1.song.id : $0.score > $1.score }
    let page = matches.dropFirst(min(q.offset ?? 0,matches.count)).prefix(q.limit ?? 10)
    let rows = page.compactMap { result -> Object? in
      guard let record = table[result.song.id] else { return nil }
      let i = result.first
      var row = result.song.djSummary
      row["layer_only"] = material[result.song.id]?.rawValue
      row["start_seconds"] = RegionMap.rounded(Double(record.rows[i].start))
      row["end_seconds"] = RegionMap.rounded(Double(record.rows[i+width-1].end))
      row["start_bar"] = i*2+1
      row["timing"] = record.grid
      row["low_relative_db"] = Int(result.low.rounded())
      row["level_change_db"] = Int(result.rise.rounded())
      if result.voice >= 0 { row["voice_percent"] = Int((100*result.voice).rounded()) }
      if let t = result.triad {
        row["possible_chord"] = ["C","C#","D","Eb","E","F","F#","G","Ab","A","Bb","B"][t%12]+(t < 12 ? " minor" : " major")
      }
      return row
    }
    return ["rows":rows,"indexed_tracks":table.count,"library_tracks":library.songs.count,"total_matches":matches.count,
            "evidence":"Estimates for full windows at two-bar intervals. Missing voice data is unknown. Coverage depends on local indexing."]
  }
}
