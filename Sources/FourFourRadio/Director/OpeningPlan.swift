import Foundation

/// Listener requests can be questions. Only show a set estimate once the
/// director actually starts selecting music. Never infer progress from tokens.
struct OpeningPlan: Sendable {
  struct Profile: Equatable, Sendable {
    let provider, model, access: String
    let effort: DescriptionEffort?
    init(_ director: Director) {
      provider = director.provider.rawValue
      model = director.model
      access = director.access.rawValue
      effort = director.provider == .openAI ? director.descriptionEffort : nil
    }
    var key: String { [provider,model,access,effort?.rawValue ?? ""].joined(separator:"|") }
    func matches(_ row: DescriptionUsage) -> Bool {
      row.provider == provider && row.model == model && row.access == access &&
      row.requestedEffort == effort && row.exploration != true
    }
  }

  let started: Date
  let profile: Profile
  var previous: [Double] = []
  var activity = "Reviewing your request"
  var selecting = false
  var candidates = 0
  var replies = 0
  var secondsSent = 0
  var lastResponse: Date?
  var preparing = false

  mutating func receive(_ event: DirectorMessage) {
    if let usage = event.usage {
      candidates = max(candidates,usage.tracks)
      secondsSent += usage.audioSeconds ?? 0
      replies += 1
      lastResponse = event.date
      return
    }
    guard event.sender != RadioIdentity.title else { return }
    lastResponse = event.date
    switch event.title {
    case "search_library","list_tracks","browse_library","library_coverage": activity = "Searching your library"
    case "explore_connections","connect_tracks": activity = "Comparing track pairings"
    case "inspect_tracks": activity = "Checking the shortlist"
    case "find_passages","inspect_region": activity = "Checking phrases and cue points"
    case "listen": activity = "Requesting an audio preview"
    case "check_handoff","preview_transition": activity = "Checking the transition"
    case "arrange_set","compose_passage","revise_passage": activity = "Arranging the decks"
    case "compare_transitions": activity = "Comparing transitions"
    case "rehearse_passage","audition_transition": activity = "Rehearsing the mix"
    case "request_stems","compare_stems","layer_sources": activity = "Checking stems and layers"
    case "sample_bank","groovebox": activity = "Working on samples"
    case "set_studio": activity = "Editing a recorded set"; selecting = false; return
    case "reserve_opening","start_opening": activity = "Preparing the first track"
    case "choose_tracks": activity = "Preparing the queue"
    case "Web search": activity = "Searching the web"; return
    case "recall_notes","review_saved_work","repertoire": activity = "Checking saved ideas"; return
    case "read_set","handwritten_set_notes": activity = "Reviewing the set"; selecting = false; return
    case "reply","Reply": activity = "Preparing a reply"; selecting = false; return
    default: return
    }
    selecting = true
  }

  func clock(at now: Date) -> String {
    let elapsed = max(0,Int(now.timeIntervalSince(started)))
    return String(format:"%d:%02d",elapsed/60,elapsed%60)
  }

  var detail: String {
    var parts = [String]()
    if candidates > 0 { parts.append(candidates == 1 ? "1 track found" : "\(candidates) tracks found") }
    if secondsSent > 0 { parts.append("\(secondsSent)s of audio sent") }
    if replies > 0 { parts.append(replies == 1 ? "1 model reply" : "\(replies) model replies") }
    if parts.isEmpty { parts.append("Waiting for the first model reply") }
    return parts.joined(separator:"  ·  ")
  }

  func estimate(at now: Date) -> String? {
    let elapsed = max(0,now.timeIntervalSince(started))
    let wait = now.timeIntervalSince(lastResponse ?? started)
    if preparing { return "Loading audio" }
    if wait >= 45 { return "No new reply for \(Int(wait))s" }
    guard selecting, previous.count >= 3 else { return nil }
    // A broad, rounded interval avoids a false countdown. Retire the forecast
    // once this request outlasts the usual range, even if it keeps making calls.
    let times = previous.sorted()
    let trim = times.count/5
    let low = times[trim]-elapsed, high = times[times.count-1-trim]-elapsed
    if high <= 0 { return "Longer than usual" }
    let upper = Int(ceil(high/30))*30
    let lower = max(0,Int(low/30)*30)
    if upper <= 30 { return "Est. under 30s left" }
    if upper <= 90 && lower < 60 { return "Est. up to \(upper)s left" }
    let a = lower/60, b = (upper+59)/60
    if a == 0 || a == b { return "Est. up to \(b) min left" }
    return "Est. \(a)–\(b) min left"
  }

  // Earlier releases stored set starts and response durations separately.
  // Only use contiguous runs ending immediately before the first played cue.
  static func historical(starts: [Date], rows: [DescriptionUsage], profile: Profile) -> [Double] {
    var result = [Double]()
    for start in starts.sorted(by: >).prefix(20) {
      var cursor = start, count = 0
      for row in rows where row.date <= start {
        let gap = cursor.timeIntervalSince(row.date)
        guard gap >= -0.1, gap <= (count == 0 ? 5 : 30),
              profile.matches(row), let seconds = row.responseSeconds, (0.01...600).contains(seconds) else { break }
        cursor = row.date.addingTimeInterval(-seconds)
        count += 1
      }
      let duration = start.timeIntervalSince(cursor)
      if count >= 2 && (1...1800).contains(duration) { result.append(duration) }
      if result.count == 12 { break }
    }
    return result
  }
}
