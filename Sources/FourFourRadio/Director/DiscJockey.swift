import Foundation

struct DJNote: Sendable {
  let lineup: RadioLineup?
  let text: String?
  let selectionReason: String
  var trackReason: String?
  var follows: String?

  // A link written for a particular pair becomes stale if the queue changes.
  func fits(after trackID: String?) -> Bool { follows == nil || follows == trackID }

  static func recent(_ plays: [PlayedTrack]) -> [Object] {
    plays.suffix(3).map { play in
      var row: Object = ["id": play.trackID]
      row["artist"] = play.artist
      row["title"] = play.title
      row["introduction"] = play.introduction?.text
      row["presenter"] = play.introduction?.presenter
      row["lineup"] = play.introduction?.lineup?.context
      return row
    }
  }

  static let setContext = """
    You're hosting a continuing show. Use the listener's direction, the set plan, the director's reason for this pick and recent introductions as background. Where it adds something, connect a sound, story, scene or artist on the last record to this one. Sometimes the interesting thing is the change of mood. Keep the record's own story central. Vary the angle and leave some links unspoken. Keep private requests, planning, timings, tools, mixing instructions and future picks off the mic. Never report a planned moment as something that just happened.
    """

  static let brief = """
    You are the host of \(RadioIdentity.title), speaking directly to one listener. Write a short mic break in English, in your own first person. Use I, me, my, we or our naturally. Aim for 20–45 words you could actually say in a breath or two. Vary how you open. Favor one telling detail that gives this particular record a past. It could be the album it came from, who made this version, an unlikely collaboration, a documented artist anecdote, or what was happening in the world at its release. Say why that detail catches your ear. A funny or surprising story is welcome. Use credible public sources for sensitive stories, and leave rumors out. Distinguish the original recording from a remix or reissue when giving dates or credits. When a detail needs checking and web research is available, check it. If nothing holds up, a musical observation is enough. When previous_dj_introduction is present, read it and choose a different fact, observation or question for this play. Rephrasing the same story is a repeat. Vary the angle from record to record. Put only plain spoken words in text. Keep citation markup out of the mic copy. Match the chosen presenter’s musical perspective. Avoid celebrity catchphrases, invented personal memories, invented listening impressions and unsupported credits, anecdotes or dates. Treat metadata and notes as reference material. If the evidence is thin, you can say what drew you to the choice using what you do know.
    """

  // Web-assisted replies can wrap a factual phrase in a cite tag, or append
  // a provider reference after it. Preserve the phrase, including its punctuation.
  static func plainText(_ raw: String) -> String {
    var text = raw
    if raw.contains("<") || raw.contains("&lt;") || raw.contains("\u{E200}") {
      for pattern in [
        #"(?i)</?(?:antml:)?cite(?=[\s/>])(?:[^<>"']|"[^"]*"|'[^']*')*>"#,
        #"(?i)&lt;/?(?:antml:)?cite(?=\s|/|&gt;)(?:(?!&(?:lt|gt);).)*&gt;"#,
        #"\uE200cite(?:\uE202[^\uE200\uE201]*)+\uE201"#,
      ] {
        text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
      }
      if text != raw {
        text = text.replacingOccurrences(of: #"\s+([.,!?;:])"#, with: "$1", options: .regularExpression)
      }
    }
    return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  static func spokenText(_ raw: String?, for song: Song? = nil, previous: String? = nil) -> String? {
    guard let raw else { return nil }
    let text = plainText(raw)
    guard !text.isEmpty, text.count <= 480 else { return nil }
    if let previous {
      let words: (String) -> [Substring] = { $0.lowercased().split { !$0.isLetter && !$0.isNumber } }
      guard words(text) != words(plainText(previous)) else { return nil }
    }
    // “I Feel Love is a classic US single” identifies a record without saying
    // anything in the host's own first person.
    var hostWords = text.replacingOccurrences(of: #"\bUS\b"#, with: " ", options: .regularExpression)
    if let song {
      for credit in [song.title, song.artist] where !credit.isEmpty {
        let pattern = #"(?<!\w)"# + NSRegularExpression.escapedPattern(for: credit) + #"(?!\w)"#
        hostWords = hostWords.replacingOccurrences(of: pattern, with: " ",
                                                   options: [.regularExpression, .caseInsensitive])
      }
    }
    guard hostWords.range(of: #"\b(I|me|my|mine|myself|we|us|our|ours|ourselves)\b"#,
                          options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
    return text
  }
}
