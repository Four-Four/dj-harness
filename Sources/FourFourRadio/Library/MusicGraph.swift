import Foundation

extension Catalog {
  func localContinuation(from seed: Song, route: MusicGraph.Route, history: [String],
                         excluded: Set<String>) -> [Song] {
    let blocked = excluded.union(material.keys).union([seed.id])
    let sequence = graph.continuation(from: seed.id, in: self, route: route, history: history,
                                      excluded: blocked, count: 3)
    guard sequence.isEmpty, route == .explore else { return sequence }
    // Also works during index loading, or with sparse metadata.
    let eligible = songs.filter { !blocked.contains($0.id) }
    let recent = Set(history.suffix(20))
    let fresh = eligible.filter { !recent.contains($0.id) }
    let pool = fresh.isEmpty ? eligible : fresh
    let matches = pool.filter { $0.genre == seed.genre }
    return Array((matches.isEmpty ? pool : matches).shuffled().prefix(3))
  }
}

/// Store shared connections once as track → concept → tracks. A 2,000-track playlist
/// costs 2,000 memberships, and the director can traverse it with different filters each turn.
struct MusicGraph: Sendable {
  private(set) var revision = UUID()
  enum Route: String, CaseIterable, Sendable {
    case explore, related, sound, detour, notebook
    var title: String {
      switch self {
      case .explore: "Explore"
      case .related: "Shared roots"
      case .sound: "Similar sound"
      case .detour: "Different genre"
      case .notebook: "Saved pairings"
      }
    }
  }
  struct Match: Identifiable, Sendable {
    let song: Song
    let reasons: [String]
    var id: String { song.id }
  }

  private struct Link: Hashable, Sendable {
    enum Kind: String, Sendable { case credit, label, tag, playlist, album, genre, character }
    let kind: Kind
    let name: String

    var weight: Double {
      switch kind {
      case .credit: 0.82
      case .label: 0.78
      case .tag: 1.0
      case .character: 0.42
      case .playlist: 0.60
      case .album: 0.65
      case .genre: 0.34
      }
    }
  }

  // Compare like with like. Measurements from short excerpts are never substituted
  // for whole-track 4/4 measurements, including in hard search filters.
  private struct Texture: Sendable {
    struct Section: Sendable {
      let bass: Double
      let high: Double?
      let attacks: Double
      let spread: Double
      let width: Double?

      func distance(to other: Self) -> Double {
        let low = bass - other.bass
        let onset = attacks - other.attacks
        let dynamics = spread - other.spread
        var squared = low * low + onset * onset + dynamics * dynamics
        var count = 3.0
        if let high, let value = other.high {
          squared += (high - value) * (high - value)
          count += 1
        }
        if let width, let value = other.width {
          squared += (width - value) * (width - value)
          count += 1
        }
        return sqrt(squared / count)
      }
    }
    let sections: [Section]
    let full: SIMD4<Double>?

    init(_ excerpts: [[String: Double]]?, _ sound: [String: Double]?) {
      sections = (excerpts ?? []).compactMap { row -> Section? in
        guard let level = row["rms_dbfs"], level > -55,
              let bass = row["low_band_power_fraction_180hz"],
              let attacks = row["level_rises_per_second"],
              let spread = row["level_spread_db_p90_p10"] else { return nil }
        return Section(bass: bass, high: row["high_band_power_fraction_3khz"].map { sqrt(max(0, $0)) },
          attacks: min(1, attacks / 12), spread: min(1, spread / 24), width: row["side_power_fraction"])
      }
      if let sound, let weight = sound["bass_weight"], let energy = sound["energy"],
         let density = sound["rhythmic_density"], let brightness = sound["brightness"] {
        full = SIMD4(weight, brightness, energy, density)
      } else { full = nil }
    }

    func similarity(to other: Self) -> (Double, String)? {
      func distance(_ a: SIMD4<Double>, _ b: SIMD4<Double>) -> Double {
        let delta = a - b
        return sqrt((delta * delta).sum() / 4)
      }
      if let full, let target = other.full {
        return (max(0, 1 - 3 * distance(full, target)), "Similar 4/4 sound measurements")
      }
      guard !sections.isEmpty, !other.sections.isEmpty else { return nil }
      let count = min(sections.count, other.sections.count)
      let left = (sections.count - count) / 2, right = (other.sections.count - count) / 2
      var total = 0.0
      for i in 0..<count { total += sections[left + i].distance(to: other.sections[right + i]) }
      let same = total / Double(count)
      if count == 3, let tail = sections.last, let opening = other.sections.first {
        let change = tail.distance(to: opening)
        if change + 0.06 < same {
          return (max(0, 1 - 4 * (change + 0.06)), "Similar texture in late and early excerpts")
        }
      }
      return (max(0, 1 - 4 * same), "Similar bass and dynamics in excerpts")
    }
  }

  private struct Evidence {
    var roots = 0.0
    var sound = 0.0
    var reasons: [(Double, String)] = []
    var characterMatches = 0

    // Process the rarest tags first. The second tag corroborates the first.
    // Together they can contribute at most 0.56, below a suggested style (0.65).
    mutating func addCharacter(_ weight: Double, _ reason: String) {
      guard characterMatches < 2 else { return }
      let contribution = characterMatches == 0 ? weight : weight / 3
      characterMatches += 1
      roots += contribution
      reasons.append((contribution, reason))
    }
  }
  private struct Candidate {
    let index: Int
    let score: Double
    let roots: Double
    let sound: Double
    let different: Bool
    let reasons: [(Double, String)]
  }

  private var links = [String: [Link]]()
  private var members = [Link: [Int]]()
  private var taggedRecordings = 0
  private var textures = [Int: Texture]()
  private(set) var vocabulary = MusicalVocabulary()
  private var nextTags = [String: [String]]()
  private var recommendations = [String: [Int: String]]()
  var pairingCount: Int { recommendations.values.reduce(0) { $0 + $1.count } }
  private var positions = [String: Int]()
  private(set) var profiles = [String: RecordingProfile]()
  private(set) var material = [String: RadioMaterial]()
  private(set) var pendingDescriptions = 0
  private(set) var descriptionText = [String: String]()
  private(set) var sampled = 0
  private(set) var interpreted = 0
  private(set) var comparedIDs = [String]()
  var count: Int { positions.count }
  var measuredIDs: Set<String> { Set(positions.compactMap { textures[$0.value] == nil ? nil : $0.key }) }

  init() {}

  init(catalog: Catalog, profiles: [String: RecordingProfile]) throws {
    self.profiles = profiles
    material = catalog.index.material
    for (id, profile) in profiles where material[id] == nil {
      guard let song = catalog.byID[id], let tags = profile.interpretation?.tags else { continue }
      material[id] = RadioMaterial.identifiedByReview(song, tags: tags)
    }
    vocabulary = try MusicalVocabulary(songs: catalog.songs, profiles: profiles, excluding: Set(material.keys))
    for (i, song) in catalog.songs.enumerated() {
      try Task.checkCancellation()
      positions[song.id] = i
      let fields = catalog.index.entries[i].fields
      var terms = Set<Link>()
      func add(_ kind: Link.Kind, _ values: [String]?) {
        for value in values ?? [] where !value.isEmpty {
          guard !["unknown", "various", "various artists", "untitled", "all"].contains(value) else { continue }
          terms.insert(Link(kind: kind, name: value))
        }
      }
      for field in [LibraryField.artist, .remixer, .composer] { add(.credit, fields[field]) }
      add(.genre, fields[.genre])
      add(.album, fields[.album])
      add(.tag, fields[.tag]?.map(MusicalVocabulary.canonical))
      add(.label, fields[.label])
      add(.playlist, fields[.playlist])
      let profile = profiles[song.id]
      if profile?.audioComparison != nil { comparedIDs.append(song.id) }
      if let note = profile?.interpretation {
        interpreted += 1
        add(.character, note.tags.map { MusicalVocabulary.canonical(librarySearchText($0)) })
        nextTags[song.id] = Set(note.next.map { MusicalVocabulary.canonical(librarySearchText($0)) }).sorted()
        descriptionText[song.id] = librarySearchText(([note.character] + note.tags).joined(separator: " "))
      }
      let excerpts = profile?.excerpts ?? catalog.sound.savedExcerpts[song.id]
      if excerpts != nil { sampled += 1 }
      let timbre = Texture(excerpts, catalog.sound.byID[song.id])
      if !timbre.sections.isEmpty || timbre.full != nil { textures[i] = timbre }
      links[song.id] = Array(terms)
      // Keep measurements and seed links for manual browsing, but never
      // recommend a component as a complete record.
      guard material[song.id] == nil else { continue }
      if profile?.interpretation == nil { pendingDescriptions += 1 }
      if terms.contains(where: { $0.kind == .character }) { taggedRecordings += 1 }
      for term in terms { members[term, default: []].append(i) }
    }
    comparedIDs.sort {
      (profiles[$0]?.audioComparison?.comparedAt ?? .distantPast) >
        (profiles[$1]?.audioComparison?.comparedAt ?? .distantPast)
    }
  }

  mutating func apply(_ notes: [MusicNote]) {
    var links = [String: [Int: String]]()
    for note in notes where note.trackIDs.count == 2 {
      let from = note.trackIDs[0], to = note.trackIDs[1]
      guard from != to, material[from] == nil, material[to] == nil,
            positions[from] != nil, let i = positions[to] else { continue }
      links[from, default: [:]][i] = String(note.text.prefix(180))
    }
    if links != recommendations {
      recommendations = links
      revision = UUID()
    }
  }

  private func evidence(from seed: String) -> [Int: Evidence] {
    var found = [Int: Evidence]()
    for (i, reason) in recommendations[seed] ?? [:] {
      found[i] = Evidence(roots: 1.4, reasons: [(1.4, "Notebook · " + reason)])
    }
    let suggestions = nextTags[seed] ?? []
    var character = [(Link, [Int])]()
    for term in links[seed] ?? [] {
      guard let indices = members[term], indices.count > 1 || material[seed] != nil else { continue }
      if term.kind == .character {
        // The same concept will already receive its directional vote below.
        if !suggestions.contains(term.name) { character.append((term, indices)) }
        continue
      }
      if term.kind == .playlist && indices.count > max(20, count / 3) { continue }
      let rarity = log(Double(count) / Double(indices.count)) / log(Double(max(2, count)))
      let value = term.weight * (0.35 + 0.65 * rarity)
      let reason = "\(term.kind.rawValue) · \(term.name)"
      for i in indices {
        found[i, default: Evidence()].roots += value
        found[i, default: Evidence()].reasons.append((value, reason))
      }
    }
    character.sort { a, b in
      a.1.count == b.1.count ? a.0.name < b.0.name : a.1.count < b.1.count
    }
    for (term, indices) in character {
      // Untagged tracks tell us nothing about a tag's frequency. Each halving
      // of prevalence adds one bit of information. Saturate at 1 in 64.
      let bits = log2(Double(taggedRecordings + 1) / Double(indices.count))
      let weight = term.weight * min(1, bits / 6)
      let reason = "character · \(term.name)"
      for i in indices { found[i, default: Evidence()].addCharacter(weight, reason) }
    }
    for name in suggestions {
      for match in vocabulary.matches(name) {
        let weight = match.component ? 0.65 : 0.8
        found[match.index, default: Evidence()].roots += weight
        found[match.index, default: Evidence()].reasons.append((weight, "Director suggests · \(name)"))
      }
    }
    if let index = positions[seed], let source = textures[index] {
      for (i, target) in textures {
        guard let (fit, why) = source.similarity(to: target), fit >= 0.55 else { continue }
        found[i, default: Evidence()].sound = fit
        found[i, default: Evidence()].reasons.append((fit, why))
      }
    }
    return found
  }

  func connections(from seed: String, in catalog: Catalog, excluding: Set<String>,
                   route: Route = .explore, filters: Object = [:], rotation: Int = 0) -> [Match] {
    guard let index = positions[seed], let source = catalog.byID[seed] else { return [] }
    let query = LibraryQuery(filters)
    let genre = catalog.index.entries[index].fields[.genre]?.first
    let artist = catalog.index.entries[index].fields[.artist]?.first
    var pool = [Candidate]()
    for (i, facts) in evidence(from: seed) where i != index {
      let song = catalog.songs[i]
      let entry = catalog.index.entries[i]
      let sound = catalog.sound.byID[song.id] ?? [:]
      guard song.id != seed, material[song.id] == nil, !excluding.contains(song.id),
            query.matches(song, entry, sound, description: descriptionText[song.id]) else { continue }
      let otherGenre = entry.fields[.genre]?.first
      let different = genre != nil && otherGenre != nil && genre != otherGenre
      if route == .detour && !different { continue }
      if route == .related && facts.roots == 0 { continue }
      if route == .sound && facts.sound == 0 { continue }
      if route == .notebook && recommendations[seed]?[i] == nil { continue }

      // Randomness is fixed within a request, including subsequent pages. A compatible
      // handover can break a close tie, but even a huge tempo change costs nothing.
      var hash = Hasher()
      hash.combine(rotation)
      hash.combine(song.id)
      let variation = Double(hash.finalize() & 0xffff) / 65535
      let preference = Double(query.score(song, entry, sound, description: descriptionText[song.id])) / 1000
      let repeatArtist = artist != nil && entry.fields[.artist]?.first == artist
      var score = preference + variation * 0.16 - (repeatArtist ? 0.22 : 0)
      if let a = source.bpm, let b = song.bpm, abs(a - b) <= 3 { score += 0.01 }
      if !source.key.isEmpty && song.key == source.key { score += 0.005 }
      pool.append(Candidate(index: i, score: score, roots: facts.roots, sound: facts.sound,
        different: different, reasons: facts.reasons))
    }

    // Keep independent ways into the collection. A run of close label matches shouldn't
    // crowd the sound matches and cross-genre options off the first page.
    func ranked(_ lane: Route) -> [Candidate] {
      func score(_ item: Candidate) -> Double {
        switch lane {
        case .sound: item.score + 2 * item.sound
        case .related: item.score + item.roots
        default: item.score + item.roots + 0.8 * item.sound
        }
      }
      return pool.filter { item in
        switch lane {
        case .sound: item.sound > 0
        case .related: item.roots > 0
        case .detour: item.different
        case .notebook: recommendations[seed]?[item.index] != nil
        case .explore: true
        }
      }.sorted { a, b in
        let left = score(a), right = score(b)
        return left == right ? a.index < b.index : left > right
      }
    }
    var routes: [Route] = route == .explore ? [.explore, .sound, .detour, .related] : [route]
    if route == .explore, recommendations[seed] != nil { routes.insert(.notebook, at: 1) }
    var lanes = routes.map { ranked($0).makeIterator() }
    var results = [Match]()
    var visited = Set<String>()
    var artists = Set<String>()
    var extras = [Match]()
    let end = min(pool.count, query.offset) + query.limit
    while results.count < end {
      let previous = visited.count
      for lane in lanes.indices {
        while let item = lanes[lane].next() {
          let song = catalog.songs[item.index]
          guard visited.insert(song.id).inserted else { continue }
          let reasons = item.reasons.sorted { $0.0 > $1.0 }.prefix(3).map(\.1)
          let match = Match(song: song, reasons: reasons)
          let artistKey = catalog.index.entries[item.index].fields[.artist]?.first ?? song.id
          if artists.insert(artistKey).inserted { results.append(match) }
          else { extras.append(match) }
          break
        }
      }
      if previous == visited.count { break }
    }
    return Array((results + extras).dropFirst(query.offset).prefix(query.limit))
  }

  // A listener can start a local station from a record without a provider call.
  // Keep the direction for every hop. A short history is relaxed only when the
  // route runs out of records. Skips and unreadable files stay excluded.
  func continuation(from seed: String, in catalog: Catalog, route: Route,
                    history: [String], excluded: Set<String>, count: Int) -> [Song] {
    var sequence = [Song]()
    var anchor = seed
    var blocked = excluded.union([seed])
    let recent = Set(history.suffix(20))
    for _ in 0..<count {
      let rotation = Int.random(in: 0..<Int.max)
      func choices(excluding ids: Set<String>) -> [Match] {
        connections(from: anchor, in: catalog, excluding: ids, route: route,
                    filters: ["limit": 12], rotation: rotation)
      }
      var options = choices(excluding: blocked.union(recent))
      if options.isEmpty { options = choices(excluding: blocked) }
      guard !options.isEmpty else { break }
      let prior = Array(history.suffix(4)) + sequence.map(\.id) + [anchor]
      let artists = Set(prior.compactMap { catalog.byID[$0]?.artist.nonempty })
      let fresh = options.filter { !artists.contains($0.song.artist) }
      let pool = fresh.isEmpty ? options : fresh
      // Mostly draw near the top, with room to take the less obvious turn.
      let draw = Double.random(in: 0..<1)
      var song: Song = pool[Int(draw * draw * Double(pool.count))].song
      if let a = catalog.byID[anchor]?.bpm, let b = song.bpm, b > 0,
         !(0.94...1.06).contains(a / b) { song.handover = .fade }
      sequence.append(song)
      anchor = song.id
      blocked.insert(anchor)
    }
    return sequence
  }
}
