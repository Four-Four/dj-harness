// SPDX-License-Identifier: MIT
import Foundation

extension SelectionSession {
  /// Results from one model response. Audio becomes eligible for playback
  /// only after the following model request has succeeded.
  final class ToolReply {
    var immediate: Selection?
    var results = [Object]()
    var selection: Selection?
    var chosenBeatportPage: URL?
    var matchedSearch = false
    var searches = [Data]()
    var attachments = [AudioComparison.Passage]()
  }

  func dispatch(_ response: ModelReply, policy: Round, notes: String) async throws -> ToolReply {
    let blocks = response.blocks
    let round = policy.number, finish = policy.finish, allowed = policy.allowed
    let reply = ToolReply()
    var posted = false
    if director.web {
      for url in Director.webSources(in: blocks) where !sources.contains(url) { sources.append(url) }
    }
    for block in blocks {
      await director.showReply(block, turn: round, library: catalog)
      try Task.checkCancellation()
      guard let kind = block["type"] as? String, ["function_call", "tool_use"].contains(kind),
        let call = (block["call_id"] ?? block["id"]) as? String
      else { continue }
      var args: Object
      if let raw = block["arguments"] as? String {
        args = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? Object ?? [:]
      } else {
        args = block["input"] as? Object ?? [:]
      }
      args.removeValue(forKey: "clip_reports")
      var answer = "Unknown tool."
      let rawName = block["name"] as? String ?? ""
      let toolName =
        director.provider == .openAI && director.access == .account && rawName.hasPrefix("radio.")
        ? String(rawName.dropFirst("radio.".count)) : rawName
      let namespace = block["namespace"] as? String
      let recognized =
        (namespace == nil || namespace == "radio") && (allowed?.contains(toolName) ?? true)
      if director.provider == .anthropic, !recognized, allowed != nil {
        answer = finish ? "Call choose_tracks with the eligible IDs already supplied."
          : "Use search_library or browse_library to find eligible tracks first."
      }
      if ["list_tracks", "search_library", "explore_connections", "find_passages"].contains(toolName),
         let key = try? JSONSerialization.data(withJSONObject: [toolName, args], options: [.sortedKeys]) {
        reply.searches.append(key)
      }
      if let review {
        guard recognized, RecordingReview.tools.contains(toolName) || toolName == "reply" else {
          reply.results.append(toolOutput(call,"Only recorded set review is available."))
          continue
        }
        if toolName == "review_performance" {
          if let id = args["recording"] as? String, UUID(uuidString:id) != review.id {
            reply.results.append(toolOutput(call,"Review only the selected recording."))
            continue
          }
          args["recording"] = review.id.uuidString
        }
        if toolName == "reply" {
          reply.selection = Selection(ids:[],reason:DJTurn.clean(args["message"] as? String ?? ""),notes:notes,sources:[],replyOnly:true)
          continue
        }
        if toolName == "save_note" {
          let ids = args["track_ids"] as? [String] ?? []
          guard !ids.isEmpty, ids.allSatisfy({ review.credits[$0] != nil }) else {
            reply.results.append(toolOutput(call,"Attach recording track IDs to the observation."))
            continue
          }
          args["source"] = "Recorded set review · " + review.id.uuidString
          args["tags"] = ["recording-review"]
          args["key"] = "Performance " + review.id.uuidString + " · " + String((args["key"] as? String ?? "").prefix(48))
        }
      }
      let choosing = toolName == "choose_tracks"
      let finalCall = recognized && (choosing || (toolName == "reply" && dj != nil))
      let choice: PlaybackChoice
      do {
        choice = finalCall ? try await prepareChoice(toolName,args:args,policy:policy) : PlaybackChoice()
      } catch let issue as PlayerIssue {
        reply.results.append(toolOutput(call,issue.localizedDescription))
        continue
      }
      switch recognized ? toolName : "" {
      case "tool_help" where dj != nil:
        answer = try DJToolHelp.lookup(args, tools: response.tools, audio: clipBudget > 0)
      case "read_result" where compact:
        answer = delivery.read(args)
      case "post_chat" where dj?.spoken == false:
        if !posted, let inbox = dj?.inbox, let message = args["message"] as? String {
          answer = await inbox.post(message)
          posted = true
        } else { answer = "Use one message per response." }
      case "reserve_opening":
        if listenerTurn, !opened, let clock = dj?.openingClock, await dj?.inbox?.hasPending != true,
           let id = args["id"] as? String, seen.contains(id), !blocked.contains(id),
           catalog.material[id] == nil, let song = catalog.byID[id] {
          answer = await clock.reserve(song,reason:args["reason"] as? String)
        } else { answer = "Choose an eligible track for a stopped set." }
      case "start_opening":
        answer = try await startOpening(args,hasSelection:reply.selection != nil)
      case "read_set" where listenerTurn:
        if let set = dj?.playedSet {
          answer = try SetNotes.page(set, from: args["from_cue"] as? Int ?? 1)
        }
      case "handwritten_set_notes" where listenerTurn:
        if let set = dj?.playedSet {
          reply.immediate = Selection(ids: [], reason: "", notes: notes, sources: [], replyOnly: true,
                           setNotes: SetNotes(set, arguments: args))
          return reply
        }
      case "reply" where dj != nil:
        if reply.selection == nil, let dj {
          reply.selection = Selection(ids: [], reason: DJTurn.clean(args["message"] as? String ?? ""),
            notes: String((args["notebook"] as? String ?? notes).prefix(3000)),
            sources: Array(sources.prefix(8)), setPlan: (args["set_plan"] as? String).map { String($0.prefix(3000)) },
            mixIntents: choice.intents, replyOnly: true, transport: listenerTurn ? (args["transport"] as? String).flatMap(DJTurn.Transport.init) : nil)
          reply.selection?.applyWork(args, turn: dj, listenerTurn: listenerTurn)
          reply.selection?.auditions = choice.accepted
          reply.selection?.passages = choice.performances
        }
        continue
      case "choose_tracks":
        let comment = args["reason"] as? String
        if let ids = args["ids"] as? [String], ids.count <= (dj == nil ? 4 : DJTurn.maxTracks), ids.allSatisfy(seen.contains),
          ids.allSatisfy({ catalog.material[$0] == nil || catalog.material[$0] == requested }),
          Set(ids).count == ids.count, dj != nil || comment?.nonempty != nil,
          let memo = args["notebook"] as? String ?? (dj == nil ? nil : notes)
        {
          let reason = comment ?? ""
          guard let timing = choiceTiming(args) else {
            answer = "Use queued or now for timing."
            break
          }
          let action = (args["queue_action"] as? String).flatMap(QueueAction.init)
          if args["queue_action"] != nil && action == nil {
            answer = "Use append or replace for queue_action."
            break
          }
          reply.selection = Selection(
            ids: ids, reason: dj == nil ? String(DJNote.plainText(reason).prefix(1200)) : DJTurn.clean(reason), notes: String(memo.prefix(3000)),
            sources: Array(sources.prefix(8)), timing: listenerTurn && !opened ? timing : .queued,
            queueAction: action, setPlan: (args["set_plan"] as? String).map { String($0.prefix(3000)) })
          if let dj { reply.selection?.applyWork(args, turn: dj, listenerTurn: listenerTurn) }
          for request in args["handovers"] as? [Object] ?? [] {
            if let id = request["id"] as? String, ids.contains(id),
               let style = request["style"] as? String {
              reply.selection?.handovers[id] = RadioHandover(rawValue: style)
            }
          }
          reply.selection?.mixIntents = choice.intents
          reply.selection?.auditions = choice.accepted
          reply.selection?.passages = choice.performances
          for intro in args["introductions"] as? [Object] ?? [] where dj == nil {
            guard let id = intro["id"] as? String, ids.contains(id), let song = catalog.byID[id] else { continue }
            reply.selection?.lineups[id] = RadioLineup.parse(intro, artist: song.artist)
            if let why = (intro["why_this_track"] as? String)?.nonempty {
              reply.selection?.trackReasons[id] = String(DJNote.plainText(why).prefix(400))
            }
            if let previous = (intro["after_id"] as? String)?.nonempty {
              guard previous != id, onDeck.contains(previous) || ids.contains(previous) else { continue }
              reply.selection?.introductionLinks[id] = previous
            }
            if let text = DJNote.spokenText(intro["text"] as? String, for: song,
                                            previous: catalog.previousIntroduction(for: song)?.text) {
              reply.selection?.introductions[id] = text
            }
          }
          if webAvailable && director.beatportDiscovery && searchCount > 0,
            let raw = args["beatport_url"] as? String, let url = URL(string: raw)
          {
            reply.chosenBeatportPage = Director.beatportTrackPage(url)
          }
          continue
        }
        answer =
          "Select up to \(dj == nil ? 4 : DJTurn.maxTracks) distinct eligible IDs from your results."
      default:
        if recognized {
          if let value = try await studioTool(toolName,args,reply:reply) { answer = value }
          else if let value = try await auditionTool(toolName,args,reply:reply) { answer = value }
          else if let value = try await libraryTool(toolName,args,reply:reply) { answer = value }
        }
      }
      let sent = compact ? delivery.compact(toolName,answer,args:args) : answer
      var event = DirectorMessage.result(round,tool:toolName,value:sent,arguments:args,library:catalog)
      event.delivery = .init(tool:String(toolName.prefix(60)),bytes:sent.utf8.count,original:answer.utf8.count)
      await director.transcript?(event)
      reply.results.append(toolOutput(call,sent))
    }
    return reply
  }
}
