// SPDX-License-Identifier: MIT
import Foundation

extension SelectionSession {
  // Open the research session before charging the first clip. Its initial
  // allowance must include the audio that addAudition records as used.
  private func attach(_ clip: AudioComparison.Passage, to reply: ToolReply) throws {
    if memory != nil { try djLibrary().addAudition(clip,ids:clip.trackIDs) }
    else { reply.attachments.append(clip) }
    clipBudget -= clip.seconds
  }

  func studioTool(_ toolName: String, _ args: Object, reply: ToolReply) async throws -> String? {
    var answer = "Unknown tool."
    switch toolName {
    case "request_stems":
      guard mixPoints, let jobs = dj?.stems, (args["id"] == nil) != (args["ids"] == nil) else {
        answer = "Supply a known recording ID or a list of ids."
        break
      }
      guard args["check_only"] == nil || args["check_only"] is Bool else {
        answer = "Use true or false for check_only."
        break
      }
      let single = args["id"] as? String
      let ids = single.map { [$0] } ?? (args["ids"] as? [String] ?? [])
      do {
        let status = try await studio.stemRequests(ids,jobs:jobs,checkOnly:args["check_only"] as? Bool == true, set:try StemSet.request(args), original:args["model"] as? String == "original",
          library:catalog,active:activeByID) { id in
            seen.contains(id) || onDeck.contains(id) || loopIDs.contains(id) || research?.knows(id) == true
              || history.suffix(20).contains(id)
          }
        if let single, let value = status[single] { answer = value }
        else { answer = try Director.json(status) }
      } catch let issue as PlayerIssue { answer = issue.localizedDescription }
    case "check_plan":
      guard dj != nil, mixPoints else { break }
      do {
        let checked = try studio.checkPlan(args,library:catalog,active:activeByID,delivered:delivered) {
          seen.contains($0) || onDeck.contains($0)
        }
        answer = try Director.json(checked)
      } catch { answer = error.localizedDescription }
    case "compare_transitions":
      guard dj != nil, mixPoints else { break }
      do {
        let compared = try await TransitionComparison.run(args,studio:studio,library:catalog,active:activeByID,
          current:current,playback:playback,next:queued.first?.id,firstID:auditions.count+1,
          allowance:director.canSendClips ? clipBudget : 0) { id in
            seen.contains(id) || onDeck.contains(id) || research?.knows(id) == true
          }
        var response = compared.response
        if !compared.clips.isEmpty {
          for clip in compared.clips { try attach(clip,to:reply) }
          response["seconds_left"] = clipBudget
        }
        answer = try Director.json(response)
        for id in compared.takes.keys.sorted(by:{ $0.localizedStandardCompare($1) == .orderedAscending }) {
          if let take = compared.takes[id] { remember(id,take) }
        }
      } catch {
        try Task.checkCancellation()
        answer = (error as? PlayerIssue)?.localizedDescription ?? "Cannot compare these alternatives."
      }
    case "set_studio":
      guard listenerTurn, dj != nil, mixPoints, dj?.recordingReview == nil else { break }
      do {
        let result = try await studio.editSet(args,library:catalog,active:activeByID)
        if let tracks = result["tracks"] as? [String:String] { seen.formUnion(tracks.keys) }
        answer = try Director.json(result)
      } catch {
        try Task.checkCancellation()
        answer = (error as? PlayerIssue)?.localizedDescription ?? "Cannot edit the recording. Check its source and available disk space."
      }
    case "repertoire", "review_performance":
      guard dj != nil, mixPoints else { break }
      do {
        if toolName == "repertoire" {
          let id = "mix-\(auditions.count+1)"
          let (info,take) = try await studio.repertoire(args,library:catalog,active:activeByID,takes:delivered,nextID:id)
          if let take { auditions[id] = take }
          if let tracks = info["tracks"] as? [String:String] { seen.formUnion(tracks.keys) }
          answer = try Director.json(info)
        } else {
          let (report,clip) = try await studio.performanceReview(args,library:catalog,
            allowance:director.canSendClips ? clipBudget : 0,takes:delivered)
          answer = report
          if let clip { try attach(clip,to:reply) }
        }
      } catch {
        try Task.checkCancellation()
        answer = (error as? PlayerIssue)?.localizedDescription ?? "Cannot use that saved performance."
      }
    case "arrange_set":
      guard let dj, mixPoints, dj.deckControl != nil else { break }
      let ids = args["append_ids"] as? [String] ?? []
      guard ids.count <= DJTurn.maxTracks, Set(ids).count == ids.count,
            ids.allSatisfy({ seen.contains($0) && !blocked.contains($0) && !onDeck.contains($0) }),
            ids.allSatisfy({ catalog.byID[$0] != nil }) else {
        return "Append only distinct, eligible library IDs outside this queue."
      }
      let additions = ids.compactMap { catalog.byID[$0] }
      do {
        answer = try await studio.arrange(args,dj:dj,library:catalog,active:activeByID,additions:additions) {
          seen.contains($0) || onDeck.contains($0) || loopIDs.contains($0) || research?.knows($0) == true
        }
        if !ids.isEmpty, let report = try JSONSerialization.jsonObject(with:Data(answer.utf8)) as? Object,
           report["appended"] as? [String] == ids {
          queued += additions
          onDeck += ids
          for song in additions { activeByID[song.id] = song }
        }
      } catch {
        try Task.checkCancellation()
        answer = (error as? PlayerIssue)?.localizedDescription ?? "Could not prepare all sections."
      }
    case "compare_stems", "revise_passage", "shape_delay", "groovebox", "sample_bank", "layer_sources", "compose_passage", "rehearse_passage", "check_handoff", "deck_status", "schedule_passage":
      guard let dj, mixPoints else { break }
      do {
        let result = try await studio.perform(toolName,args:args,dj:dj,library:catalog,active:activeByID,
          allowance:director.canSendClips ? clipBudget : 0) { id in
            seen.contains(id) || onDeck.contains(id) || loopIDs.contains(id) || research?.knows(id) == true
              || (["compare_stems","sample_bank","layer_sources","deck_status"].contains(toolName) && history.suffix(20).contains(id))
          }
        answer = result.0
        if let clip = result.1 { try attach(clip,to:reply) }
      } catch {
        try Task.checkCancellation()
        answer = (error as? PlayerIssue)?.localizedDescription ?? "Could not prepare this passage. Check sources and cues."
      }
    default: return nil
    }
    return answer
  }
}
