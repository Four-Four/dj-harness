import Foundation

/// Index complete musical concepts, before the search index strips separators.
/// A director's direction is a soft link. Explicit library filters stay literal.
struct MusicalVocabulary: Sendable {
  struct Match: Sendable {
    let index: Int
    let component: Bool
  }

  private var postings = [String: [Match]]()

  // Alternate spellings and common names for the same style. Never infer a
  // specific style from its parent ("house" cannot stand in for "acid house").
  private static let aliases = [
    "breaks": "breakbeat", "breakbeats": "breakbeat", "break beat": "breakbeat", "break beats": "breakbeat",
    "drum and bass": "drum bass", "drum n bass": "drum bass", "dnb": "drum bass",
    "d b": "drum bass", "d n b": "drum bass", "drumandbass": "drum bass",
    "ukg": "uk garage", "2step": "2 step", "two step": "2 step",
    "rnb": "r b", "rhythm and blues": "r b", "hiphop": "hip hop",
    "psytrance": "psy trance", "hard groove": "hardgroove", "synth pop": "synthpop",
    "afrohouse": "afro house", "techhouse": "tech house", "deeptech": "deep tech",
    "jacking house": "jackin house",
    "nudisco": "nu disco", "chillout": "chill out",
    "a cappella": "acapella", "acapellas": "acapella", "accapella": "acapella",
    "vocal hooks": "vocal hook", "chord stab": "chord stabs", "hand drums": "hand percussion"
  ]

  static func canonical(_ normalized: String) -> String {
    aliases[normalized] ?? normalized
  }

  static func terms(_ raw: String) -> Set<String> {
    var result = Set<String>()
    func add(_ text: String) {
      let name = canonical(librarySearchText(text))
      if !["", "unknown", "various", "various artists", "untitled", "all", "other"].contains(name),
         name.contains(where: \.isLetter) { result.insert(name) }
    }
    add(raw)
    func split(_ value: String) -> [String] {
      value.components(separatedBy: CharacterSet(charactersIn: "/,;|"))
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    // Keep modifiers attached to the style. "Raw" in a techno category
    // is not sufficient evidence for a request for raw drums.
    if let open = raw.firstIndex(of: "("), raw.hasSuffix(")") {
      let root = String(raw[..<open])
      add(root)
      for qualifier in split(String(raw[raw.index(after: open)...].dropLast())) {
        add(qualifier + " " + root)
      }
    } else {
      for part in split(raw) {
        add(part)
        // Some stores encode a category prefix and a genre with a hyphen.
        // Do not generally split hyphens (e.g. hip-hop or psy-trance).
        if part.lowercased().hasPrefix("dance-") { add(String(part.dropFirst(6))) }
        switch librarySearchText(part) {
        case "melodic house techno":
          add("melodic house")
          add("melodic techno")
        case "drum bass jungle", "drum and bass jungle":
          add("drum bass")
          add("jungle")
        default: break
        }
      }
    }
    return result
  }

  init() {}

  init(songs: [Song], profiles: [String: RecordingProfile], excluding: Set<String> = []) throws {
    var cache = [String: (full: String, terms: Set<String>)]()
    for (index, song) in songs.enumerated() {
      try Task.checkCancellation()
      guard !excluding.contains(song.id) else { continue }
      var concepts = [String: Bool]()
      func include(_ raw: String) {
        guard !raw.isEmpty else { return }
        let entry: (full: String, terms: Set<String>)
        if let existing = cache[raw] {
          entry = existing
        } else {
          entry = (Self.canonical(librarySearchText(raw)), Self.terms(raw))
          cache[raw] = entry
        }
        for name in entry.terms {
          // Prefer the full term. Repeated evidence earns only one vote.
          concepts[name] = (concepts[name] ?? false) || name == entry.full
        }
      }
      include(song.genre)
      song.myTags.forEach(include)
      profiles[song.id]?.interpretation?.tags.forEach(include)
      for (name, direct) in concepts {
        postings[name, default: []].append(Match(index: index, component: !direct))
      }
    }
  }

  func matches(_ normalized: String) -> [Match] { postings[Self.canonical(normalized)] ?? [] }
}
