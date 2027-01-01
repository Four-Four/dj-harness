import Foundation

/// The DJ proposes follow-ups. Only the local listener can authorize them.
struct DJTurn: Sendable {
  let messages: [ChatLine]
  let playing: Bool
  var requestLimit = 12
  var followUp: FollowUp?
  var canSchedule = false
  var research: DJResearchBudget?
  var previousResearch: String?
  var spoken = false
  var mixPreferences = ""
  var mixFeedbackDue: [String:String]?
  var spending: DJSpending?
  var deckControl: (@MainActor @Sendable (PassageCommand) async -> String)?
  var recordingReview: RecordingReview?
  var startOpening: (@MainActor @Sendable ([Song],[PassagePlayer]) async throws -> Playhead)?
  var openingClock: OpeningClock?
  var playbackReceipts: [String] = []
  var stems: RadioStems?
  var stemUpdates: (@MainActor @Sendable (_ freshOnly: Bool) -> [Object])?
  var chat = MixChat()
  var searches = DJSearchSets()
  var playedSet: PlayedSet?
  var sampleBank = RadioSampleBank()
  var inbox: ListenerInbox?
  var reserveBars = 0
  var connection: DJConnection?
  var restartingRequest = false
  static let maxTracks = 15

  struct FollowUp: Sendable, Equatable {
    let seconds: Int
    let purpose: String
    let suggestedRequests: Int

    static let review = FollowUp(seconds: 0, purpose:
      "Review played transitions using saved listening notes and deck cues.")

    static let arrange = FollowUp(seconds: 0, purpose:
      "Prepared arrangements are running low. Check deck_status and plan the next passage, including what to do between transitions. Set plan_ahead_bars to 0 when finished.")

    static let stems = FollowUp(seconds: 0, purpose:
      "New stems are ready. Check stem_updates and the time left. Would independent stem_moves on either main deck improve this mix? Keep the scheduled version if it works better.")

    static let ongoing = FollowUp(seconds: 0, purpose:
      "Check the set first, including opportunities to layer within a track. When it is ready, explore overlooked parts of the collection and research musical connections for future sets.")

    private init(seconds: Int, purpose: String) {
      self.seconds = seconds
      self.purpose = purpose
      suggestedRequests = 8
    }

    init?(_ value: Any?) {
      guard let object = value as? Object, let seconds = object["seconds"] as? Int,
            seconds > 0, seconds <= Int(Int32.max),
            let task = (object["purpose"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonempty
      else { return nil }
      self.seconds = seconds
      purpose = String(task.prefix(600))
      let suggestion = object["suggested_requests"] as? Int ?? 8
      // Only the suggestion is bounded. The listener can choose a larger number.
      suggestedRequests = (1...100).contains(suggestion) ? suggestion : 8
    }

    static let schema: Object = [
      "type": "object", "additionalProperties": false, "required": ["seconds", "purpose"],
      "description": "Choose when to return for background research. You can schedule further work on the same track. Describe the purpose for the listener and suggest a reasonable number of model requests for the work. The app asks for permission and counts requests across visits. Routine refills happen automatically.",
      "properties": ["seconds": ["type": "integer", "minimum": 1] as Object,
                     "suggested_requests": ["type": "integer", "minimum": 1, "maximum": 100] as Object,
                     "purpose": ["type": "string", "maxLength": 600] as Object] as Object
    ]
  }

  enum Transport: String { case pause, resume, skip }

  static let activitySchema: Object = ["type": "string", "maxLength": 450,
    "description": "One or two concrete sentences for the public activity panel. What did you find or decide for this set?"]

  static func addWorkFields(to fields: inout Object, schedule: Bool, metered: Bool) {
    fields["activity"] = activitySchema
    if schedule {
      fields["plan_ahead_bars"] = ["type":"integer","minimum":0,"maximum":256,
        "description":"Ask for a planning visit when fewer than this many arranged bars remain. Optional, within authorized research and spending. 0 stops these visits. Omit to keep current setting."] as Object
    }
    fields["mix_question"] = ["type": "string", "maxLength": 240,
      "description": "One listener question about the last transition, only when mix_feedback_due is supplied."] as Object
    fields["suggested_mix_preferences"] = ["type": "string", "maxLength": MixPreferences.limit,
      "description": "Only on explicit request to remember a personal mixing preference across sets. Proposed complete defaults shared by all models on this Mac. Exclude technical fixes."] as Object
    if schedule {
      var schema = FollowUp.schema
      if metered {
        schema["description"] = "Schedule another visit within the shared hourly budget. Give the purpose and delay in seconds."
        var properties = schema["properties"] as? Object ?? [:]
        properties.removeValue(forKey: "suggested_requests")
        schema["properties"] = properties
      }
      fields["check_back"] = schema
      fields["caught_up"] = ["type": "boolean", "description": "Wait for a new track or listener direction before researching further."] as Object
    }
  }

  var conversation: [[String: String]] {
    messages.suffix(24).map { ["role": $0.listener ? "listener" : "dj", "text": $0.text] }
  }

  static func clean(_ text: String) -> String {
    String(text.prefix(16000)).components(separatedBy: .newlines)
      .map(DJNote.plainText).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func finalText(_ blocks: [Object]) -> String {
    let parts = blocks.flatMap { block -> [String] in
      if block["type"] as? String == "text" { return [block["text"] as? String ?? ""] }
      guard block["type"] as? String == "message", block["phase"] as? String != "commentary" else { return [] }
      return (block["content"] as? [Object] ?? []).compactMap { part in
        switch part["type"] as? String {
        case "output_text": return part["text"] as? String
        case "refusal": return part["refusal"] as? String
        default: return nil
        }
      }
    }
    return clean(parts.joined(separator: "\n\n"))
  }
}

extension Director {
  func djTools(filters: Object, memory: Bool, schedule: Bool, listener: Bool, auditions: Bool = false,
               metered: Bool = false, passages: Bool = false) -> [Object] {
    var reply: Object = [
      "message": ["type": "string", "description": "Chat with the listener. On background visits share a brief musical observation when it adds something to the set."],
      "notebook": ["type": "string"], "set_plan": ["type": "string"],
      "mix_intents": MixIntent.schema
    ]
    if listener {
      reply["transport"] = ["type": "string", "enum": ["pause", "resume", "skip"],
                           "description": "Only on a direct request for this action."] as Object
    }
    DJTurn.addWorkFields(to: &reply, schedule: schedule, metered: metered)
    if passages { reply["use_passages"] = DeckPassage.use }
    if auditions { reply["use_auditions"] = TransitionAudition.useSchema }
    var result = [tool("reply", "Finish without choosing any music. Leaves the queue in place.", reply, [])]
    if memory {
      result += explorationTools(filters: filters, audio: false, live: true).filter {
        ["connect_tracks", "review_saved_work", "save_handoff", "fresh_context"].contains($0["name"] as? String ?? "")
      }
      result.append(tool("library_coverage",
        "Check genres, saved observations, pair coverage and analysis guidance. Set include_catalog to get full vocabulary and measurement statistics.",
        ["include_catalog":["type":"boolean"]], []))
    }
    return result
  }
}

extension LibraryExploration.Session {
  func djResearch(_ name: String, _ args: Object, known: Set<String>) throws -> Object {
    offerToDJ(known)
    if name == "library_coverage" {
      var info: Object = ["coverage": try coverage()]
      if args["include_catalog"] as? Bool == true { info["catalog"] = library.summary }
      info["analysis_handoff"] = try memory.guidance()?.analysis
      info["next_analysis"] = try memory.analysisReview()?.nextAnalysis
      info["previous_summary"] = try memory.analysisReview()?.summary
      return info
    }
    let result = try perform(name, args)
    if name == "save_handoff", result["saved"] as? Bool == true {
      try saveReview(answer: args["summary"] as? String ?? "")
    }
    if name == "connect_tracks" { try refreshGraph() }
    return result
  }
}
