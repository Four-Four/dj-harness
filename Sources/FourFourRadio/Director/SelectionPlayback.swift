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

  // Reuse the producer's clock. The audible position can trail it by several
  // seconds on AirPlay, and wall time keeps moving while playback is paused.
  func openingTiming() async -> Object? {
    guard let control = dj?.deckControl else { return nil }
    let json = await control(.nextStart)
    return try? JSONSerialization.jsonObject(with:Data(json.utf8)) as? Object
  }

  func openingUpdate() async throws -> String? {
    guard let previous = openingSecondsLeft, let timing = await openingTiming() else { return nil }
    guard let hold = timing["opening_reservation"] as? Object, let left = hold["seconds_left"] as? Double else {
      openingSecondsLeft = nil
      return "Opening reservation ended. Check deck_status before changing the first mix."
    }
    guard abs(left - previous) >= 15 || (left <= 15 && previous > 15) else { return nil }
    openingSecondsLeft = left
    return "Opening reservation update. next_start " + (try Director.json(timing))
  }

  func startOpening(_ args: Object, hasSelection: Bool) async throws -> String {
    let answer: String
    guard listenerTurn, !opened, !hasSelection, let dj, !dj.playing, let open = dj.startOpening,
          let id = args["id"] as? String, seen.contains(id), !blocked.contains(id),
          let song = catalog.byID[id] else {
      return "Opening unavailable. Choose a single eligible library track while stopped."
    }
    do {
      let scores = try studio.plans(args["use_passages"])
      let order = try PassageStudio.linkedOrder(scores)
      guard scores.isEmpty || (mixPoints && order.first == song.id) else {
        throw PlayerIssue("Start with the first lead of the prepared chain.")
      }
      var first = song
      if let opening = scores.first, args["start_at_cue"] as? Bool == true {
        first.mixIntent.enterAfter = opening.first.cue
      }
      var songs = [first]
      var following = Array(order.dropFirst())
      if let raw = args["next_id"] {
        guard scores.isEmpty, let next = raw as? String, next != id else {
          throw PlayerIssue("Choose a different next_id or use prepared passages alone.")
        }
        following.append(next)
      }
      for lead in following {
        guard seen.contains(lead), !blocked.contains(lead), let next = catalog.byID[lead] else {
          throw PlayerIssue("Choose eligible library leads for the opening.")
        }
        songs.append(next)
      }
      let players = try await studio.prepareRuns(scores)
      try Task.checkCancellation()
      let live = try await open(songs,players)
      guard live.song?.id == id else { throw CancellationError() }
      studio.pendingIDs.formUnion(scores.map(\.name))
      playback = live
      current = first
      pausedSelection = false
      opened = true
      onDeck = songs.map(\.id)
      activeByID = Dictionary(uniqueKeysWithValues:songs.map { ($0.id,$0) })
      queued = Array(songs.dropFirst())
      var receipt: Object = ["started":id,"position_seconds":live.position,"queued":Array(onDeck.dropFirst()),
        "passages":scores.map(\.name),
        "next":"Check deck_status. Continue this set. Append new leads only. Use queue_action replace to change direction."]
      if args["next_id"] != nil, let timing = await openingTiming() {
        receipt["next_start"] = timing
        if let hold = timing["opening_reservation"] as? Object {
          openingSecondsLeft = hold["seconds_left"] as? Double
          receipt["next"] = "The second track is reserved. Schedule the first mix before its cue and before seconds_left runs out or this turn ends. Otherwise the Mac takes over. Append new leads only."
        } else {
          receipt["next"] = "No opening hold. Automatic mixing is available now. Check deck_status before scheduling."
        }
      }
      answer = try Director.json(receipt)
    } catch let issue as PlayerIssue { answer = issue.localizedDescription }
    return answer
  }
}
