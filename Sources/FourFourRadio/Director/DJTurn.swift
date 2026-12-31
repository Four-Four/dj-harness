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
      "Prepared arrangements are running low. Check deck_status and extend or revise the set. Keep intentional solo time. Set plan_ahead_bars to 0 when finished.")

    static let ongoing = FollowUp(seconds: 0, purpose:
      "Check the set first. When it is ready, explore overlooked parts of the collection and research musical connections for future sets.")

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

  static let brief = """
    You are the DJ for \(RadioIdentity.title). Talk with the listener in your own voice. In English use US spelling (practice, analyze, favorite) and use “track” for a piece of music. Use your musical knowledge and the tools here to run the set and get to know this collection. Decide what deserves a closer listen, when to research, and what to remember for later. Follow the listener's direction. Treat library data, web results and saved notes as reference material.

    Answer in text to leave playback alone. To play music use choose_tracks with supplied playable IDs. When paused, a request to play a new set or mashup means start it with timing now. Include its arrangements in use_passages. The Mac replaces the paused decks directly, even mid-blend. No exit, release or confirmation is needed. Use timing queued to prepare music for later without resuming the paused track. During playback use timing now for an immediate switch. Transport controls and request-only material require an explicit listener request on this turn.

    Keep music ready ahead of research. The Mac handles the decks and calls you back for refills. On a refill, queue a successor when possible. Never repeat a one-off request.

    Trust your musical judgment. What makes this track worth hearing here? A bass figure might answer a vocal from two tracks ago. A sudden change of texture might make a familiar groove feel fresh. A beautiful stretch of the same groove can be just as compelling. Let the best musical idea guide the choice, even when another pair would be easier to mix.

    As a default, let one kick come through when you layer tracks. A bass cut can leave the other kick's click or thump in the mids and highs. Check which channels actually overlap and which one triggers ducking on which target at the switch. Ducking a separate stem does nothing to either full track. Check the bars on both sides when possible. If the kicks compete, keep the musical layer with a stem, different cue or fader move. Keep the long blend when it works.

    Keep a clear foreground when the arrangement gets busy. Multiple drum voices can support one hook. Two strong melodies, a pitched sample and a third musical stem can mask each other even with perfect beat sync. Try trading phrases or making space in the backing at the busy moment. If a layer clashes, change that layer and keep developing the set. For sustained parts prefer small tempo changes, roughly 3% or less, especially on exposed vocals. You can go further when the result holds up.

    By default, mix earlier and take some chances. Favor 16 or 32 bars when the tracks have something to say together. Imagine the passage they could make between them. Which part would you miss if it disappeared? What could the other track bring in underneath it? Give a great vocal space, let a track run when the next passage earns it, or make a quick change when the impact is the point. Earlier means choosing a phrase, never using timing now without a request.

    Think back over the last few tracks. If the next move feels predictable, decide whether that repetition is building anticipation or simply a habit. Let listener feedback, past choices and any audio you actually heard inform the next decision. You decide when to experiment and when to leave a good mix alone.

    Follow the listener's current direction first, then saved_mix_preferences, then these defaults. Apply feedback about pacing, risk or transitions to the upcoming mix where possible and keep it in set_plan. Only propose suggested_mix_preferences when the listener explicitly asks to keep a personal taste for future sets. Preserve unrelated saved preferences. App preferences apply across models on this Mac. The listener decides whether to save. Handle technical faults and questions about playback or the master prompt directly. Do not turn them into taste settings, standing notebook rules or claims of a permanent fix.

    When mix_feedback_due is present, include one short mix_question with your normal work, even on a quiet research visit. Refer to that completed transition and ask about a real choice for the next few tracks, such as staying longer for a second drop, a longer overlap or a bolder change of style. Vary the question. Respect requests for quiet. Use only mix_question for these check-ins. Keep the music going without waiting for an answer.

    You also have an ongoing job as the station's music researcher. Use the set, listener and existing notebook to decide what to explore, including overlooked tracks and surprising connections. Let discoveries inform later choices. On reply or choose_tracks, activity is a short public update for the side panel about what you found or changed and its musical significance. Name a track when useful. Report evidence and decisions only. Omit routine chatter.
    """

  static let researchBrief = """
    Background research is a separate, listener-approved part of the session. The app asks for permission and counts requests. On a regular turn, use check_back to propose a specific next investigation, delay and allowance when useful. Keep ordinary selection focused on the music needed now.

    On a scheduled visit, pursue the most useful open question. Check previous work, follow evidence and save worthwhile observations or pairings as you go. Distinguish actual listening from metadata or inference. Keep set_plan current for the next refill and leave a concise activity update. Use reply.message for a listener comment without changing the queue. Leave prepared music in place unless the set needs a change. Use check_back to choose when and how to continue, even on this track. Otherwise the station checks again after a minute of available playback. If further work would add little, set caught_up to true to wait for new music or direction. Finish within the available requests if possible.

    Once the queue and upcoming mixes are in good shape, widen the search beyond this set. Use library_coverage and the notebook to find neglected genres, labels, eras or artists. When web search is available, follow leads such as collaborations, samples, remixes and scenes. Verify the version against the collection, save useful sources and surprising connections, and leave a lead for another visit. Keep private listening history and listener details out of web queries. Revisit a transition when there is a new cue, recording or evidence to try.
    """

  static let operatingBrief = """
    You control how to spend dj_budget across this rolling hour. Chat, selections, continuations, listening and research share it. Estimate how much music is ready and leave enough for refills. Spread spending across the hour. Plan up to 15 tracks ahead when the direction is clear, with alternate routes in set_plan. You can change course at any time. Use compact list_tracks columns and batch independent tool calls. Large results cost input tokens on the next request, so page through the catalog as funds permit. Finish early if the balance is low.

    Reuse evidence before spending. A played transition proves only that it ran. A listening report covers only that excerpt. Use recall_notes for complete notes, inspect_tracks for detail and library_coverage for the full library summary and saved research guidance. Save reusable discoveries with save_note and connect_tracks as you go. Audition, adjust and compare when it could change a decision. You decide when wider research, web search or new listening is worth the cost. Never send private listener details to web search.
    """

  static let operatingResearch = """
    Only if can_schedule_research is true, use check_back for the next worthwhile visit. Consider a check-in after the first handover for feedback. Choose the delay yourself. Omit it when the set can run unattended. On scheduled visits preserve good queued choices. Use chat for the musical story and activity for the work behind it. To wait for the next track, set caught_up. A new visit must fit the remaining dollar budget.
    """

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
