import Foundation

enum BlendTiming: String { case queued, now }
enum QueueAction: String { case append, replace }

struct Selection {
  let ids: [String]
  var reason: String
  let notes: String
  var sources: [URL]
  var timing: BlendTiming = .queued
  var queueAction: QueueAction?
  var setPlan: String?
  var memoryIssue: String?
  var beatportTrack: URL?
  var introductions: [String: String] = [:]
  var lineups: [String: RadioLineup] = [:]
  var trackReasons: [String: String] = [:]
  var introductionLinks: [String: String] = [:]
  var handovers: [String: RadioHandover] = [:]
  var mixIntents: [String: MixIntent] = [:]
  var auditions: [TransitionTake] = []
  var passages: [PassagePlayer] = []
  var connectionNotes: [MusicNote]?
  var replyOnly = false
  var setNotes: SetNotes?
  var transport: DJTurn.Transport?
  var followUp: DJTurn.FollowUp?
  var activity: String?
  var mixQuestion: String?
  var suggestedMixPreferences: String?
  var caughtUp = false
  var reserveBars: Int?

  mutating func applyWork(_ args: Object, turn: DJTurn, listenerTurn: Bool) {
    if listenerTurn, let text = args["suggested_mix_preferences"] as? String {
      let clean = DJTurn.clean(text)
      if clean.count <= MixPreferences.limit { suggestedMixPreferences = clean.nonempty }
    } else if !listenerTurn, turn.mixFeedbackDue != nil, let text = args["mix_question"] as? String {
      let clean = DJTurn.clean(text)
      if clean.count <= 240 { mixQuestion = clean.nonempty }
    }
    if let text = args["activity"] as? String { activity = String(DJTurn.clean(text).prefix(450)).nonempty }
    if let n = args["plan_ahead_bars"] as? Int, (0...256).contains(n), turn.canSchedule || n == 0 {
      reserveBars = n
    }
    guard turn.canSchedule else { return }
    followUp = DJTurn.FollowUp(args["check_back"])
    caughtUp = turn.followUp != nil && followUp == nil && args["caught_up"] as? Bool == true
  }

  func songs(in catalog: Catalog) -> [Song] {
    ids.compactMap { id in
      guard var song = catalog.byID[id] else { return nil }
      song.djNote = DJNote(lineup: lineups[id], text: introductions[id], selectionReason: reason,
                           trackReason: trackReasons[id], follows: introductionLinks[id])
      song.handover = handovers[id] ?? .automatic
      song.mixIntent = mixIntents[id] ?? MixIntent()
      return song
    }
  }
}
