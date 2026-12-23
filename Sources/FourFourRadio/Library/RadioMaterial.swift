import Foundation

/// Components can be auditioned or requested, but cannot fill a radio slot by
/// themselves. Classify each version independently, including before Describe.
enum RadioMaterial: String, Sendable {
  case acapella = "Acapella"
  case tool = "DJ tool"
  case sample = "Sample"
  case stem = "Stem"

  // Match complete words after punctuation, case and accent normalization.
  // Never match an artist name like Cappella or a bare word like "tool".
  private static let vocalPattern = #/\b(?:a ?cc?ap{1,2}el{1,2}as?|(?:tool|dj|house) ?ap+ellas?|vocals? only|isolated vocals?|dry vocals?)\b/#
  private static let toolPattern = #/\b(?:(?:dj|drum|drums|vocal|percussion|perc|loop|mixing|transition) ?tools?|tool mix)\b/#
  private static let stemPattern = #/\b(?:stems|(?:drums?|vocals?|bass|instrumental|synth|guitar|piano|fx) stem|drums only|bass only|isolated (?:drums|bass))\b/#
  private static let samplePattern = #/\b(?:sample packs?|loop samples?|sample loops?|sound effects?|dj drops?|dj samples?|radio jingles?)\b/#
  private static let fullPattern = #/\b(?:(?:original|extended|radio|full|club|album|main|instrumental) (?:edit|mix|version)|remix|original acetate)\b/#

  private static func version(_ text: String) -> Self? {
    if text.contains(vocalPattern) { return .acapella }
    if text.contains(toolPattern) { return .tool }
    if text.contains(stemPattern) { return .stem }
    if text.contains(samplePattern) { return .sample }
    return nil
  }

  private static func category(_ text: String) -> Self? {
    switch text {
    case "samples", "sample", "loops", "loop", "sfx", "fx", "one shot", "one shots", "sample pack",
         "loop samples", "drum loops", "sound effects", "dj drops", "jingles": return .sample
    case "dj tool", "dj tools", "djtools", "djtool", "mix tools", "tools": return .tool
    case "stems", "stem": return .stem
    default: return version(text)
    }
  }

  static func identify(_ song: Song, title: String, genre: String, tags: [String]) -> Self? {
    if let kind = version(title) { return kind }
    let file = librarySearchText(song.url.deletingPathExtension().lastPathComponent)
    if let kind = version(file) { return kind }
    if let kind = category(genre) { return kind }
    for tag in tags {
      if let kind = category(tag) { return kind }
    }
    // Titles such as "The Loop" and "Warehouse Tool" can be complete records.
    // Compilations and playlists often contain both the full and isolated versions.
    if song.title.lowercased().hasSuffix("(tool)") || song.title.lowercased().hasSuffix("[tool]") {
      return .tool
    }
    if title.contains(fullPattern) || file.contains(fullPattern) { return nil }
    if song.playlists.contains(where: { $0.caseInsensitiveCompare("Samples") == .orderedSame }) {
      return .sample
    }
    if song.duration > 0 && song.duration < 90 {
      if title.contains(#/\b(?:loops?|samples?|sfx|fx|drlp|one shots?)\b/#) ||
         file.contains(#/\b(?:loops?|samples?|sfx|fx|drlp|one shots?)\b/#) { return .sample }
    }
    return nil
  }

  static func identifiedByReview(_ song: Song, tags: [String]) -> Self? {
    // "DJ tool" is also used to describe full-length club records. Require a
    // short excerpt for that inference. Never reject a track for "vocal house".
    let names = Set(tags.map(librarySearchText))
    if !names.isDisjoint(with: ["acapella", "acappella", "accapella", "a cappella", "a capella",
                                "vocals only", "isolated vocals", "vocal only"]) { return .acapella }
    if !names.isDisjoint(with: ["vocal stem", "drum stem", "isolated drums"]) { return .stem }
    guard song.duration > 0, song.duration < 90 else { return nil }
    if !names.isDisjoint(with: ["dj tool", "club tool", "drum tool"]) { return .tool }
    if !names.isDisjoint(with: ["one shot", "sample loop", "loop sample", "sound effect"]) { return .sample }
    return nil
  }

  // A fresh listener request can opt in to one kind through search. No room
  // suggestion, past instruction, notebook entry or refill can open this path.
  static func requested(in message: String) -> Self? {
    let text = librarySearchText(message)
    guard text.contains(#/\b(?:play|queue|hear|audition|put on)\b/#),
          !text.contains(#/\b(?:no|never|not|don t|dont|without|avoid|skip|exclude|stop|except|instead)\b/#)
    else { return nil }
    if let kind = version(text) { return kind }
    if text.contains(#/\b(?:play|queue|hear|audition|put on) (?:me )?(?:(?:a|the|that|this) )?(?:samples?|loops?|one shots?)\b/#) { return .sample }
    if text.contains(#/\bstem\b/#) { return .stem }
    return nil
  }
}
