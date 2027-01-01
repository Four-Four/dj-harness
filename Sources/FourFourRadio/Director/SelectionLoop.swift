// SPDX-License-Identifier: MIT
import Foundation

extension SelectionSession {
  func run(notes: String) async throws -> Selection {
    let fixedTools = fixedSchema(), audioEnabled = clipBudget > 0
    for round in 1...roundLimit {
      try Task.checkCancellation()
      let policy = policy(for:round)
      turns += try await limits.reminders(round:round,resumingServerTurn:resumingServerTurn)
      if !resumingServerTurn, let message = await dj?.inbox?.take() {
        turns.append(["role":"user","content":"Listener update during this set. Keep useful work and adapt as needed. Respond directly to any question.\n" + message])
        context["conversation"] = (context["conversation"] as? [[String:String]] ?? []) + [["role":"listener","text":message]]
      }
      if !resumingServerTurn, !opened, round > 1, let clock = dj?.openingClock, await clock.waiting {
        let status = await clock.planningUpdate
        turns.append(["role":"user","content":status])
      }
      if !resumingServerTurn, let update = try await openingUpdate() {
        turns.append(["role":"user","content":update])
      }
      if !resumingServerTurn, !policy.finish, (opened || dj?.playing == true),
         let inbox = dj?.inbox, await inbox.chatDue() {
        turns.append(["role":"user","content":"Station update: a minute or more without a DJ message. If the listener wants chat, share a musical detail via post_chat alongside your next tools, or cue a line for an upcoming beat. Respect quiet requests."])
      }
      if !resumingServerTurn, policy.allowed == nil, mixPoints, let dj, !dj.spoken,
         review == nil, opened || dj.playing,
         let updates = await dj.stemUpdates?(true), !updates.isEmpty {
        let info = try Director.json(updates)
        turns.append(["role":"user","content":"Station update. New stems for pending music. stem_updates \(info)"])
      }
      // Ride an existing request, including long planning turns. No new
      // wake-up, audio upload, or change to the cached station prefix.
      if !resumingServerTurn, policy.allowed == nil, mixPoints, clipBudget >= 4,
         let dj, !dj.spoken, review == nil, opened || dj.playing,
         let handoff = dj.sampleBank.recent.monitor.offerLatest() {
        let info = try Director.json(handoff)
        turns.append(["role":"user","content":"Station update. Actual handoff available for optional review_performance with evidence_id and listen:true (4s). \(info)"])
      }
      guard let response = try await exchange(policy,fixedTools:fixedTools,audioEnabled:audioEnabled) else { continue }
      let blocks = response.blocks, previousCandidates = seen.count
      let reply = try await dispatch(response,policy:policy,notes:notes)
      if let immediate = reply.immediate { return immediate }
      var selection = reply.selection, results = reply.results, attachments = reply.attachments
      if let research { attachments += research.takeClips() }
      if dj != nil, !response.paused {
        let text = DJTurn.finalText(blocks)
        if let pick = selection, pick.reason.isEmpty, !text.isEmpty {
          selection?.reason = text
        } else if selection == nil, results.isEmpty, !text.isEmpty {
          selection = Selection(ids: [], reason: text, notes: notes, sources: Array(sources.prefix(8)), replyOnly: true)
        }
      }
      if dj != nil, !listenerTurn, dj?.followUp == nil, queued.isEmpty, round < roundLimit,
         selection?.replyOnly == true, !askedForSuccessor {
        askedForSuccessor = true
        // A spoken answer alone cannot fill an empty deck. Ask once within the
        // same request budget and close every open tool call before continuing.
        for block in blocks {
          guard let raw = block["name"] as? String, ["reply", "radio.reply"].contains(raw),
                let call = (block["call_id"] ?? block["id"]) as? String else { continue }
          results.append(toolOutput(call,"Queue is empty."))
        }
        if director.provider == .openAI { turns += results }
        else if !results.isEmpty { turns.append(["role": "user", "content": results]) }
        turns.append(["role": "user", "content": "The next deck is empty. Choose music to continue the set, or call choose_tracks with empty ids if there is no match."])
        missingToolCall = true
        pendingClips = attachments
        continue
      }
      // Providers may emit the choice before a note in the same reply.
      if var selection {
        if !attachments.isEmpty {
          await director.transcript?(.init(round, RadioIdentity.title, "Clip skipped",
            "The DJ finished in the same reply that requested audio. Those clips were not sent."))
        }
        selection.memoryIssue = memoryIssue
        if changedNotes { selection.connectionNotes = try? memory?.connectionNotes() }
        if let chosenBeatportPage = reply.chosenBeatportPage,
          let cited = sources.compactMap(Director.beatportTrackPage).first(where: {
            $0.lastPathComponent == chosenBeatportPage.lastPathComponent
          })
        {
          selection.beatportTrack = cited
          selection.sources.removeAll { Director.beatportTrackPage($0)?.lastPathComponent == cited.lastPathComponent }
        }
        return selection
      }
      resumingServerTurn = director.provider == .anthropic && response.paused
        && results.isEmpty
      if resumingServerTurn { continue }
      if let handoff = research?.takeHandoff(), attachments.isEmpty {
        context["your_handoff"] = String(handoff.prefix(4000))
        context["clip_seconds_available"] = clipBudget
        await limits.describe(in:&context,completed:round)
        turns = try opening()
        displayed = 0
        repeatedSearches = 0
        previousSearches = []
        delivery.newContext()
        suppliedNotes.removeAll()
        continue
      }
      continueAfterTools(reply,previousCandidates:previousCandidates,attachments:attachments)
      if let update = await limits.balance(after:round,usageTotal:usageTotal) { turns.append(update) }
    }
    throw PlayerIssue(
      "\(RadioIdentity.title) stopped after \(roundLimit) model replies. The model made \(searchCount) library searches and had \(seen.count) eligible tracks, but returned no valid selection."
    )
  }

  private func continueAfterTools(_ reply: ToolReply, previousCandidates: Int, attachments: [AudioComparison.Passage]) {
    let matchedSearch = reply.matchedSearch, searches = reply.searches, results = reply.results
    // Seeing a whole catalogue first must not make subsequent, narrower
    // queries look like a loop. Only repeated identical queries count.
    repeatedSearches = matchedSearch && searches == previousSearches
      && seen.count == previousCandidates ? repeatedSearches + 1 : 0
    previousSearches = searches
    missingToolCall = results.isEmpty
    if results.isEmpty {
      if webAvailable && director.beatportDiscovery && searchCount > 0 && seen.isEmpty,
        sources.contains(where: { Director.beatportTrackPage($0) != nil })
      {
        missingToolCall = false
        turns.append(["role": "user", "content": "If the search found the requested recording, call choose_tracks with the verified beatport_url. Use empty ids when no playable local track fits."])
      } else if dj != nil {
        missingToolCall = false
        turns.append(["role": "user", "content": "Continue or finish with a reply."])
      } else {
        turns.append([
          "role": "user",
          "content": seen.isEmpty
            ? "Call search_library to get playable IDs."
            : "Call choose_tracks with the selected IDs.",
        ])
      }
    } else if director.provider == .openAI {
      turns += results
      pendingClips = attachments
    } else {
      turns.append(["role": "user", "content": results])
    }
  }
}
