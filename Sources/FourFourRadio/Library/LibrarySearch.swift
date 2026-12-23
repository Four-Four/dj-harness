import Foundation

enum LibraryField: String, CaseIterable {
  case title, artist, album, remixer, composer, label, genre, playlist, tag, key

  func values(_ song: Song) -> [String] {
    switch self {
    case .title: [song.title]
    case .artist: [song.artist]
    case .album: [song.album]
    case .remixer: [song.remixer]
    case .composer: [song.composer]
    case .label: [song.label]
    case .genre: [song.genre]
    case .playlist: song.playlists
    case .tag: song.myTags
    case .key: [song.key]
    }
  }
}

func librarySearchText(_ value: String) -> String {
  let folded = value.replacingOccurrences(of: "♯", with: "#").replacingOccurrences(
    of: "♭", with: "b"
  ).folding(
    options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
    locale: Locale(identifier: "en_US_POSIX"))
  let words = folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "#" })
    .joined(separator: " ")
  return words.isEmpty ? folded.trimmingCharacters(in: .whitespacesAndNewlines) : words
}

struct LibraryIndex: Sendable {
  struct Entry: Sendable {
    let fields: [LibraryField: [String]]
    let text: String
  }
  struct Term: Sendable {
    let name: String
    let count: Int
    var json: Object { ["name": name, "tracks": count] }
  }
  let entries: [Entry]
  let terms: [LibraryField: [String: Term]]
  let popular: [LibraryField: [Term]]
  let dated: Int
  private(set) var material = [String: RadioMaterial]()
  let songsByArtistFirstWord: [Substring: [Int]]

  init(_ songs: [Song]) {
    var cache: [String: String] = [:]
    var counts: [LibraryField: [String: Term]] = [:]
    var entries: [Entry] = []
    var byArtistFirstWord: [Substring: [Int]] = [:]
    entries.reserveCapacity(songs.count)
    for (i, song) in songs.enumerated() {
      var fields: [LibraryField: [String]] = [:]
      for field in LibraryField.allCases {
        for raw in field.values(song) where !raw.isEmpty {
          let term = cache[raw] ?? librarySearchText(raw)
          cache[raw] = term
          guard !term.isEmpty, fields[field]?.contains(term) != true else { continue }
          fields[field, default: []].append(term)
          let prior = counts[field]?[term]
          counts[field, default: [:]][term] = Term(
            name: prior?.name ?? raw, count: (prior?.count ?? 0) + 1)
        }
      }
      if let kind = RadioMaterial.identify(song, title: fields[.title]?.first ?? "",
                                            genre: fields[.genre]?.first ?? "", tags: fields[.tag] ?? []) {
        material[song.id] = kind
      }
      if let first = fields[.artist]?.first?.split(separator: " ", maxSplits: 1).first {
        byArtistFirstWord[first, default: []].append(i)
      }
      entries.append(
        Entry(
          fields: fields,
          text: LibraryField.allCases.flatMap { fields[$0] ?? [] }.joined(separator: " ")))
    }
    self.entries = entries
    songsByArtistFirstWord = byArtistFirstWord
    self.terms = counts
    popular = counts.mapValues { Array($0.values.sorted(by: Self.moreCommon).prefix(8)) }
    dated = songs.filter { $0.year != nil }.count
  }

  static func moreCommon(_ lhs: Term, _ rhs: Term) -> Bool {
    lhs.count == rhs.count ? lhs.name < rhs.name : lhs.count > rhs.count
  }
}

struct LibraryQuery {
  let text: String
  let words: [Substring]
  let fields: [(LibraryField, [String])]
  let years: (min: Int?, max: Int?)
  let tempo: (min: Double?, max: Double?)
  let preferred: [String]
  let targetBPM: Double?
  let targets: [String: Double]
  let minimumSound: [String: Double]
  let maximumSound: [String: Double]
  let offset: Int
  let limit: Int

  init(_ args: Object) {
    func terms(_ key: String) -> [String] {
      let raw = args[key] as? [String] ?? (args[key] as? String).map { [$0] } ?? []
      return Array(Set(raw.map(librarySearchText).filter { !$0.isEmpty }))
    }
    text = librarySearchText(args["query"] as? String ?? "")
    words = text.split(separator: " ")
    fields = LibraryField.allCases.compactMap { field in
      let values = terms(field.rawValue)
      return values.isEmpty ? nil : (field, values)
    }
    years = (args["year_min"] as? Int, args["year_max"] as? Int)
    tempo = ((args["bpm_min"] as? NSNumber)?.doubleValue, (args["bpm_max"] as? NSNumber)?.doubleValue)
    preferred = terms("prefer")
    targetBPM = (args["target_bpm"] as? NSNumber)?.doubleValue
    func soundValues(_ key: String) -> [String: Double] {
      (args[key] as? [String: Double] ?? [:]).filter {
        LibrarySoundIndex.traits.contains($0.key) && (0...1).contains($0.value)
      }
    }
    targets = soundValues("sound")
    minimumSound = soundValues("sound_min")
    maximumSound = soundValues("sound_max")
    offset = max(0, args["offset"] as? Int ?? 0)
    limit = min(30, max(1, args["limit"] as? Int ?? 20))
  }

  func matches(_ song: Song, _ entry: LibraryIndex.Entry, _ sound: [String: Double],
               description: String? = nil) -> Bool {
    for (key, min) in minimumSound where sound[key].map({ $0 >= min }) != true { return false }
    for (key, max) in maximumSound where sound[key].map({ $0 <= max }) != true { return false }
    if let min = years.min, song.year.map({ $0 >= min }) != true { return false }
    if let max = years.max, song.year.map({ $0 <= max }) != true { return false }
    if let min = tempo.min, song.bpm.map({ $0 >= min }) != true { return false }
    if let max = tempo.max, song.bpm.map({ $0 <= max }) != true { return false }
    for (field, allowed) in fields {
      guard let values = entry.fields[field],
        values.contains(where: { value in
          allowed.contains(where: { field == .key ? value == $0 : value.contains($0) })
        })
      else { return false }
    }
    return words.allSatisfy { entry.text.contains($0) || description?.contains($0) == true }
  }

  func score(_ song: Song, _ entry: LibraryIndex.Entry, _ sound: [String: Double],
             description: String? = nil) -> Int {
    // A named recording takes precedence over softer musical preferences.
    var identity = 0
    for (field, allowed) in fields
    where [.title, .artist, .remixer, .composer, .album, .label].contains(field)
      && entry.fields[field]?.contains(where: allowed.contains) == true
    {
      identity += 1
    }
    if !text.isEmpty {
      let title = entry.fields[.title]?.first ?? ""
      let artist = entry.fields[.artist]?.first ?? ""
      if text == title || text == artist || text == artist + " " + title
        || text == title + " " + artist
      {
        identity += 4
      } else if title.contains(text) || artist.contains(text) {
        identity += 2
      }
    }
    var fit = preferred.reduce(0.0) { $0 + (entry.text.contains($1) || description?.contains($1) == true ? 1 : 0) }
    var signals = preferred.count
    if let targetBPM {
      if let bpm = song.bpm { fit += 1 / (1 + abs(bpm - targetBPM) / 5) }
      signals += 1
    }
    for (trait, target) in targets {
      if let measured = sound[trait] { fit += 1 - abs(measured - target) }
      signals += 1
    }
    return identity * 1001 + Int((1000 * fit / Double(max(1, signals))).rounded())
  }
}

struct LibraryPage {
  let total: Int
  let offset: Int
  let rows: [Song]
  let toInspect: [Song]
  let fullyMeasured: Int?
  func response(catalog: Catalog, compact: Bool = false) -> Object {
    func row(_ song: Song) -> Object {
      guard compact else { return catalog.modelMetadata(song) }
      var summary = song.djSummary
      summary["request_only"] = catalog.material[song.id]?.rawValue
      return summary
    }
    var page: Object = ["total_matches": total, "tracks": rows.map(row)]
    if let fullyMeasured { page["matches_with_all_sound_targets_measured"] = fullyMeasured }
    if !toInspect.isEmpty {
      page["additional_candidates_to_inspect"] = toInspect.map(row)
    }
    if rows.count < total - offset { page["next_offset"] = offset + rows.count }
    return page
  }
}

extension Catalog {
  // Available immediately after import, before the background graph load finishes.
  var material: [String: RadioMaterial] { graph.count == 0 ? index.material : graph.material }

  func modelMetadata(_ song: Song) -> Object {
    var row = song.metadata
    row["request_only"] = material[song.id]?.rawValue
    row["measured_sound"] = sound.byID[song.id]
    row["director_profile"] = graph.profiles[song.id]?.interpretation?.json
    if let previous = previousIntroduction(for: song) {
      row["previous_dj_introduction"] = ["presenter": previous.presenter, "text": previous.text]
    }
    return row
  }

  var summary: Object {
    var vocabulary: Object = [:]
    for field in LibraryField.allCases {
      var info: Object = ["distinct": index.terms[field]?.count ?? 0]
      if field != .title && field != .album {
        info["common"] = index.popular[field, default: []].map(\.json)
      }
      vocabulary[field.rawValue] = info
    }
    return [
      "playable": songs.count, "request_only": material.count, "unavailable": unavailable, "with_release_year": index.dated,
      "metadata_vocabulary": vocabulary, "measured_track_counts": sound.counts,
      "measured_percentiles": sound.percentiles, "sound_index_ready": sound.ready,
      "connections": ["indexed": graph.count, "sampled": graph.sampled, "model_reviewed": graph.interpreted],
    ]
  }

  // Manual Library tab: keep its empty search cheap during playback updates.
  func search(_ args: Object, excluding: Set<String>) -> [Song] {
    if args.count == 1, args["query"] as? String == "", excluding.isEmpty {
      return Array(songs.prefix(30))
    }
    let query = LibraryQuery(args)
    return songs.indices.lazy.filter {
      !excluding.contains(songs[$0].id)
        && query.matches(songs[$0], index.entries[$0], sound.byID[songs[$0].id] ?? [:],
                         description: graph.descriptionText[songs[$0].id])
    }
    .dropFirst(query.offset).prefix(30).map { songs[$0] }
  }

  func rankedPage(_ args: Object, excluding: Set<String>, startingAt start: Int = 0,
                  requestedMaterial: RadioMaterial? = nil, scope: DJSearchSets.Query? = nil) -> LibraryPage
  {
    let query = LibraryQuery(args)
    var matches: [(position: Int, score: Int, order: Int, occurrence: Int, covered: Bool)] = []
    func songIndex(_ position: Int) -> Int { (start + position) % songs.count }
    let ordering = args["order_by"] as? String
    var artistCounts: [Int: [String: Int]] = [:]
    var totalOnly = 0
    for position in songs.indices {
      let i = songIndex(position)
      let song = songs[i]
      if let kind = material[song.id], kind != requestedMaterial { continue }
      let entry = index.entries[i]
      let traits = sound.byID[song.id] ?? [:]
      let description = graph.descriptionText[song.id]
      guard scope?.includes(song.id) != false, !excluding.contains(song.id),
            query.matches(song, entry, traits, description: description) else { continue }
      scope?.matched(song.id)
      if scope?.countOnly == true { totalOnly += 1; continue }
      let score = query.score(song, entry, traits, description: description)
      // At equal relevance, show a spread of artists before another track by the same artist.
      let artist = entry.fields[.artist]?.first ?? song.id
      let occurrence = artistCounts[score, default: [:]][artist, default: 0]
      artistCounts[score, default: [:]][artist] = occurrence + 1
      let order: Int
      switch ordering {
      case "newest": order = song.year ?? 0
      case "highest_rated": order = song.rating
      case "least_played": order = -(song.playCount ?? Int.max)
      default: order = 0
      }
      let covered = query.targets.keys.allSatisfy { traits[$0] != nil }
      matches.append((position, score, order, occurrence, covered))
    }
    if scope?.countOnly == true {
      return LibraryPage(total:totalOnly,offset:0,rows:[],toInspect:[],fullyMeasured:nil)
    }
    matches.sort { lhs, rhs in
      if lhs.score != rhs.score { return lhs.score > rhs.score }
      if lhs.order != rhs.order { return lhs.order > rhs.order }
      if lhs.occurrence != rhs.occurrence { return lhs.occurrence < rhs.occurrence }
      return lhs.position < rhs.position
    }
    let offset = min(query.offset, matches.count)
    let slice = matches.dropFirst(offset).prefix(query.limit)
    let rows = slice.map { songs[songIndex($0.position)] }
    var toInspect: [Song] = []
    if offset == 0 && !query.targets.isEmpty {
      let missing = max(0, 4 - slice.filter { !$0.covered }.count)
      toInspect = matches.dropFirst(slice.count).lazy.filter { !$0.covered }.prefix(missing)
        .map { songs[songIndex($0.position)] }
    }
    let covered = query.targets.isEmpty ? nil : matches.count(where: { $0.covered })
    return LibraryPage(
      total: matches.count, offset: offset, rows: rows, toInspect: toInspect, fullyMeasured: covered
    )
  }

  func browse(_ args: Object, excluding: Set<String>) -> Object {
    guard let raw = args["field"] as? String, let field = LibraryField(rawValue: raw) else {
      return ["error": "Choose a field from the metadata vocabulary."]
    }
    let query = LibraryQuery(args)
    let needle = librarySearchText(args["matching"] as? String ?? "")
    let words = needle.split(separator: " ")
    var counts: [String: Int] = [:]
    for i in songs.indices {
      let entry = index.entries[i]
      guard let values = entry.fields[field], material[songs[i].id] == nil, !excluding.contains(songs[i].id),
        query.matches(songs[i], entry, sound.byID[songs[i].id] ?? [:],
                      description: graph.descriptionText[songs[i].id])
      else { continue }
      for value in values where words.allSatisfy({ value.contains($0) }) {
        counts[value, default: 0] += 1
      }
    }
    let matches = counts.sorted { left, right in
      if left.key == needle || right.key == needle {
        return left.key == needle && right.key != needle
      }
      return left.value == right.value ? left.key < right.key : left.value > right.value
    }
    let offset = min(query.offset, matches.count)
    let terms: [Object] = matches.dropFirst(offset).prefix(query.limit).map { term, count in
      ["name": index.terms[field]?[term]?.name ?? term, "tracks": count]
    }
    var result: Object = ["field": raw, "distinct_values": matches.count, "values": terms]
    if terms.count < matches.count - offset { result["next_offset"] = offset + terms.count }
    return result
  }
}
