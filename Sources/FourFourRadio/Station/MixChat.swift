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

  static let brief = """
    Let the listener in on the set as it unfolds. Share a concrete idea early in the set, then keep the conversation going as the music changes. What did you borrow from an earlier record, what just changed your mind, or what can they listen for now? Name the sound or the record. One conversational sentence in your own voice is usually enough. Choose your moments, vary the angle and respect requests for quiet or more detail.

    This applies during refills and scheduled visits too. records_since_chat counts new records since the last exchange. If it has been quiet, look for a good moment. Use reply.message or choose_tracks.reason for a thought that makes sense now. Separate plans from what has played. Only claim to have heard clips you received. Keep tool reports, routine queue work and research progress in activity. Skip repeated updates and leave space for the listener.
    """

  static let liveBrief = """
    During longer turns, use post_chat alongside other tools. Start with your first musical choice as soon as you know it. Answer listener questions promptly while you keep arranging. Talk about a record, a sound you picked out or a risk you are taking. Speak naturally. Skip progress reports and avoid repeating a post in the final answer. Leave room for the music and follow requests for less chat or silence.
    """

  static let passageBrief = """
    For a moment in a planned mix, put chat_cues on individual arrange_set sections, compose_passage or schedule_passage. The player posts your text only when that beat actually plays. When arranging well ahead, include cues across the set so the listener still hears from you between visits. A returning vocal, an unexpected combination or a change of groove is a good opportunity. Write for that moment. A cue can carry the story instead of an immediate message. Avoid repeating it in your reply.
    """
}
