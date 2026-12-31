import Foundation

/// A comment belongs to one arrangement and one listener direction. The output
/// delivers it with the rendered music, never when the model submits the plan.
struct MixChat: Sendable {
  let direction = UUID()
  var recordsSinceMessage = 0

  struct Cue: Sendable {
    let direction: UUID
    let beat: Int
    let text: String
  }

  static let schema: Object = [
    "type":"array", "maxItems":8,
    "description":"Short listener chat lines tied to musical moments in this passage. Beat 0 is the start. Leave space between lines. A revision needs its own cues. On schedule_passage this list replaces the draft's cues.",
    "items":["type":"object", "additionalProperties":false, "required":["beat","text"],
      "properties":["beat":["type":"integer","minimum":0,"maximum":767] as Object,
                    "text":["type":"string","maxLength":320] as Object]] as Object
  ]

  // Invalid commentary cannot block the music. Use the same cleanup as chat.
  func cues(_ value: Any?, beats: Int) -> [Cue] {
    guard let rows = value as? [Object] else { return [] }
    var seen = Set<Int>(), words = Set<String>()
    return rows.prefix(8).compactMap { row -> Cue? in
      guard let n = row["beat"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
            let beat = Int(exactly:n.doubleValue), (0..<beats).contains(beat),
            let raw = row["text"] as? String, let text = DJTurn.clean(raw).nonempty,
            text.count <= 320, !seen.contains(beat), words.insert(text).inserted else { return nil }
      seen.insert(beat)
      return Cue(direction:direction, beat:beat, text:text)
    }.sorted { $0.beat < $1.beat }
  }
}
