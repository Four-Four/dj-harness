// SPDX-License-Identifier: MIT
import Foundation

extension SelectionSession {
  struct PlaybackChoice {
    var intents = [String:MixIntent]()
    var accepted = [TransitionTake]()
    var performances = [PassagePlayer]()
  }

  func choiceTiming(_ args: Object) -> BlendTiming? {
    let open = pausedSelection && args["queue_action"] as? String != "append"
    return BlendTiming(rawValue: args["timing"] as? String ?? (open ? "now" : "queued"))
  }

  /// Validate the complete plan before changing playback. One retry per
  /// conflict keeps the remaining options usable at the request limit.
  func prepareChoice(_ toolName: String, args: Object, policy: Round) async throws -> PlaybackChoice {
    let round = policy.number, finish = policy.finish
    let choosing = toolName == "choose_tracks"
    var intents = [String:MixIntent]()
    var plannedSongs = activeByID
    if mixPoints {
      let ids = choosing ? (args["ids"] as? [String] ?? []) : []
      for id in ids where plannedSongs[id] == nil && seen.contains(id) {
        plannedSongs[id] = catalog.byID[id]
      }
      do {
        intents = try MixIntent.parse(args["mix_intents"],allowed:plannedSongs,
                                      playing:current?.id,position:playback.position)
      } catch {
        if round < roundLimit {
          throw PlayerIssue(error.localizedDescription)
        }
        // Keep valid records at the request limit. Retain existing
        // directions when the optional replacement could not be parsed.
        await director.transcript?(.result(round,tool:toolName,value:"Omitted invalid timing. " + error.localizedDescription))
      }
      for id in ids where intents[id] == nil { intents[id] = activeByID[id]?.mixIntent }
    }
    var accepted = [TransitionTake]()
    if director.canSendClips || mixPoints, dj != nil,
       let raw = args["use_auditions"] {
      let ids = raw as? [String] ?? []
      let takes = ids.compactMap { delivered[$0] }
      if raw is [String], ids.count <= 8, takes.count == ids.count, Set(takes.map(\.to)).count == ids.count {
        accepted = takes
      } else if !finish {
        throw PlayerIssue("Use one returned audition ID per incoming track, from an earlier reply in this turn.")
      }
    }
    var performances = [PassagePlayer]()
    if mixPoints, dj != nil, args["use_passages"] != nil || !accepted.isEmpty {
      do {
        let plans = try studio.plans(args["use_passages"])
        let check = PlanCheck.inspect(scores:plans,takes:accepted,songs:plannedSongs,intents:intents)
        if !check.issues.isEmpty {
          let reason = check.issues.joined(separator:" ")
          await director.transcript?(.result(round,tool:toolName,value:reason))
          // Ask once about each conflict. On a repeated conflict or the
          // last call retain valid choices and the listener's directions.
          if !finish, returnedConflicts.insert(reason).inserted {
            throw PlayerIssue("Nothing scheduled. " + reason + " Revise the plan or omit the conflicting choices.")
          }
          memoryIssue = "Omitted conflicting transitions. " + reason
        }
        accepted = check.takes
        if choosing, pausedSelection, choiceTiming(args) == .now {
          try PassageRack().validate(check.scores,live:nil,order:[])
        } else if !check.scores.isEmpty, let control = dj?.deckControl {
          let issue = await control(.validate(check.scores))
          if issue.hasPrefix("Rejected") { throw PlayerIssue(issue) }
        }
        performances = try await studio.prepareRuns(check.scores)
      } catch {
        try Task.checkCancellation()
        let problem = (error as? PlayerIssue)?.localizedDescription ?? "Could not prepare deck audio."
        if !finish {
          throw PlayerIssue(problem)
        }
        memoryIssue = problem
      }
    }
    return PlaybackChoice(intents:intents,accepted:accepted,performances:performances)
  }

  func startOpening(_ args: Object, hasSelection: Bool) async throws -> String {
    let answer: String
    guard listenerTurn, !opened, !hasSelection, let dj, !dj.playing, let open = dj.startOpening,
          let id = args["id"] as? String, seen.contains(id), !blocked.contains(id),
          let song = catalog.byID[id] else {
      return "Opening unavailable. Choose a single eligible library record while stopped."
    }
    do {
      let live = try await open(song)
      guard live.song?.id == id else { throw CancellationError() }
      playback = live
      current = song
      pausedSelection = false
      opened = true
      onDeck = [id]
      activeByID = [id:song]
      queued = []
      answer = try Director.json(["started":id,"position_seconds":live.position,
        "next":"Continue this set. Leave the opening out of successor ids. Use deck_status before scheduling."])
    } catch let issue as PlayerIssue { answer = issue.localizedDescription }
    return answer
  }
}
