import Foundation

extension Director {
  func listTool(_ filters: Object, analysis: Bool = false) -> Object {
    var listing = filters
    listing["columns"] = ["type": "array", "items": ["type": "string",
      "enum": LibraryExploration.Session.columns] as Object, "uniqueItems": true] as Object
    listing["limit"] = ["type": "integer", "minimum": 1] as Object
    return tool("list_tracks",
        "The local catalogue in compact rows. ID is always included. Default columns are artist and title. Omit filters for all music, or filter on any fields. Arrays mean OR, different fields mean AND. Query searches metadata and descriptions. Default limit 200. Request a larger limit, even the whole catalogue, or page with next_offset. Large results count toward context on subsequent requests." +
        (analysis ? " Sorted by ID. You can resume with the same filters and next_offset after reopening an unchanged library." : ""),
        listing, [])
  }

  func explorationTools(filters: Object, audio: Bool, live: Bool = false) -> [Object] {
    let string: Object = ["type": "string"]
    let pair: Object = ["type": "object", "additionalProperties": false,
      "properties": ["from": string, "to": string, "reason": string], "required": ["from", "to", "reason"]]
    var result = [
      listTool(filters, analysis: true),
      tool("review_saved_work",
        "Read the saved_work snapshot from the start of this context. Use next_offset for more. These pairs and note keys were committed since the handover. Older untracked entries may overlap it. Use recall_notes for details.",
        ["offset": ["type": "integer", "minimum": 0] as Object], []),
      tool("inspect_tracks",
        "Full track metadata, measurements and saved reviews for supplied IDs. For large lists you can also choose columns in list_tracks.",
        ["ids": ["type": "array", "items": string, "minItems": 1] as Object], ["ids"]),
      tool("save_note",
        "Your persistent music notebook. Choose a key and write freely. Attach the supplied recording IDs to make observations available during playback. You can add a source and tags. The listening and preserve tags give a note priority for its recordings. Reuse a key to revise your own entry.",
        ["key": string, "text": string, "source": string,
         "tags": ["type": "array", "items": string, "maxItems": 24] as Object,
         "track_ids": ["type": "array", "items": string, "maxItems": 12] as Object], ["key", "text"]),
      tool("connect_tracks",
        "Save any number of directed next-track suggestions with your musical reasons. Use supplied IDs. Repeating a pair updates its reason. Saved pairs become playable connections.",
        ["pairs": ["type": "array", "items": pair] as Object], ["pairs"]),
      tool("save_handoff",
        live ? "Save progress for later turns. Replace each supplied note in full. Omit unchanged playback_guide. This does not end the conversation or change the music." :
        "Save progress alongside other saves. Replace each supplied note in full. Omit playback_guide to keep it. To finish, include both summary and next_analysis.",
        ["analysis_handoff": ["type": "string", "maxLength": 4000, "description": "Where the next analysis should pick up. Include useful note keys or filters and page offsets."] as Object,
         "playback_guide": ["type": "string", "maxLength": 2000, "description": "How the DJ can find and use your work via recall_notes and explore_connections with route notebook. Sent on every selection."] as Object,
         "next_analysis": ["type": "string", "maxLength": 900, "description": "At completion, write 2–4 plain sentences for the listener. Assess coverage and the most useful remaining work, if any. Explain whether more audio would help, what to check and how many minutes to allow."] as Object,
         "summary": ["type": "string", "maxLength": 3000, "description": live ? "Optional summary for future turns." : "Ends this run. Omit to keep working."] as Object],
        ["analysis_handoff"]),
      tool("fresh_context",
        "Continue this run with a temporary handoff. Drops the previous conversation, including large listings and clips. Use save_handoff for future runs.",
        ["handoff": string], ["handoff"])
    ]
    if audio { result.append(listenTool) }
    return result
  }

  var listenTool: Object {
    tool("listen", "Hear a mono passage of a supplied track once. Choose any start in seconds and a duration of 1–12 seconds. Up to \(AudioComparison.batchLimit) seconds per request within the listener's allowance. Retain useful observations in text before asking for more.",
      ["id": ["type": "string"], "start_seconds": ["type": "number", "minimum": 0] as Object,
       "seconds": ["type": "integer", "minimum": 1, "maximum": 12] as Object],
      ["id", "start_seconds", "seconds"])
  }

  func explorationRequest(_ options: LibraryExploration.Options, turns: [Object], webEnabled: Bool) -> Object {
    let tools = tools(allowed: ["browse_library", "explore_connections", "recall_notes"],
                      includeWeb: webEnabled, hasMemory: true, exploration: options)
    let brief = LibraryExploration.instructions(options)
    var body: Object = ["model": model, "tools": tools]
    switch provider {
    case .openAI:
      body["instructions"] = brief
      body["input"] = turns
      body["store"] = false
      body["include"] = ["reasoning.encrypted_content"]
      if access == .account { body["stream"] = true }
      if descriptionEffort != .automatic { body["reasoning"] = ["effort": descriptionEffort.rawValue] }
    case .anthropic:
      body["system"] = brief
      body["messages"] = turns
      body["max_tokens"] = 8192
    }
    return body
  }
}

extension LibraryExploration {
  typealias Progress = ConnectionAnalysis.Progress

  static func canRetry(_ error: Error) -> Bool {
    if let issue = error as? PlayerIssue { return issue.transientConnection }
    guard let code = (error as? URLError)?.code else { return false }
    return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotFindHost,
            .cannotConnectToHost, .dnsLookupFailed].contains(code)
  }

  static func run(_ library: Catalog, director: Director, options: Options,
                  waitToRetry: (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
                  report: @Sendable (Progress) async -> Void) async throws -> Progress {
    // Recheck the active account even if the user opened the settings earlier.
    var options = options
    if options.audioSeconds > 0 && !director.canSendClips {
      options.audioSeconds = 0
      await director.transcript?(.init(1, RadioIdentity.title, "Audio unavailable",
        "Continuing with track details and local measurements. " + AudioComparison.requirement))
    }
    let session = try Session(library, director: director, options: options)
    var progress = Progress(total: options.replies, exploration: session.activity)
    await report(progress)
    let openAI = director.provider == .openAI
    var web = options.webSearch
    var turns = [try session.opening(replies: options.replies)]
    var displayed = 0
    var failures = 0
    for reply in 1...options.replies {
      try Task.checkCancellation()
      let batch = try AudioComparison.Batch(session.takeClips(), turn: reply)
      let audioSeconds = batch.seconds
      let inputs = batch.inputs(after: turns)
      var body = director.explorationRequest(options, turns: inputs, webEnabled: web)
      await director.showRequest(body, turn: reply, newInputs: inputs[displayed...])
      if director.usesAstraCache { AstraPrompt.prepare(&body, splitOpening: false) }
      displayed = turns.count
      let start = SuspendingClock.now
      let count = session.activity.records
      var receivedResponse = false
      func record(_ original: DescriptionUsage) throws {
        receivedResponse = true
        var usage = original
        usage.exploration = true
        let time = start.duration(to: .now).components
        usage.responseSeconds = Double(time.seconds) + Double(time.attoseconds) / 1e18
        if audioSeconds > 0 { usage.includeClips(seconds: audioSeconds) }
        progress.usage.add(usage)
        try session.memory.recordUsage(usage)
      }
      let response: Object
      do {
        response = try await director.request(body) {
          try record(.init(director: director, response: $0, tracks: count))
        }
      } catch {
        progress.processed = reply
        if let failure = error as? PlanFailure, let tokens = failure.reportedTokens {
          try record(.init(director: director, tracks: count, tokens: tokens))
        }
        await report(progress)
        try Task.checkCancellation()
        // Each retry uses one slot. Never retry a response after accounting
        // for it, or rerun a previous tool call to reconstruct a request.
        if !receivedResponse, canRetry(error), failures < 2, reply < options.replies {
          failures += 1
          let delay = failures == 1 ? 2 : 8
          let status = "Connection interrupted. Retrying in \(delay)s."
          session.retrying(status)
          progress.exploration = session.activity
          await report(progress)
          await director.transcript?(.init(reply, RadioIdentity.title, "Recovery", status))
          try await waitToRetry(delay)
          try Task.checkCancellation()
          let left = options.replies - reply
          var retry = "Connection interrupted. Continue from the saved results. \(left) requests remain including this one."
          if audioSeconds > 0 {
            retry += " The last \(audioSeconds)s of requested clips are unavailable. Do not infer anything from them. Ask again if needed. \(options.audioSeconds - session.activity.seconds)s remain."
          }
          if left == 1 { retry += " " + lastReply }
          turns.append(["role": "user", "content": retry])
          continue
        }
        if let failure = error as? PlanFailure, web, openAI, reply < options.replies,
           failure.concernsWebTool(at: (body["tools"] as? [Object] ?? []).count - 1) {
          web = false
          let closing = options.replies - reply == 1 ? " " + lastReply : ""
          turns.append(["role": "user", "content": "Web search is unavailable on this account." + closing])
          continue
        }
        throw error
      }
      failures = 0
      session.receivedReply()
      progress.processed = reply
      let blocks = response[openAI ? "output" : "content"] as? [Object] ?? []
      // Keep provider reasoning and tool call IDs intact, scoped to this conversation.
      if openAI {
        await batch.log(blocks, turn: reply, to: director.transcript)
        turns += batch.history
        displayed = turns.count
        turns += blocks
      } else { turns.append(["role": "assistant", "content": blocks]) }
      var results = [(index: Int, result: Object)]()
      var answer = [String]()
      // A provider can put the handover before the writes it describes.
      // Commit it last, keeping the provider's own input and result order.
      let handoffs = blocks.indices.filter {
        ["save_handoff", "radio.save_handoff"].contains(blocks[$0]["name"] as? String ?? "")
      }
      let work = blocks.indices.filter { !handoffs.contains($0) } + handoffs
      for index in work {
        let block = blocks[index]
        try Task.checkCancellation()
        await director.showReply(block, turn: reply, library: session.library)
        let type = block["type"] as? String ?? ""
        if type == "message", block["phase"] as? String != "commentary" {
          for part in block["content"] as? [Object] ?? [] where part["type"] as? String == "output_text" {
            if let text = part["text"] as? String { answer.append(text) }
          }
        } else if type == "text", let text = block["text"] as? String { answer.append(text) }
        guard type == (openAI ? "function_call" : "tool_use"),
              let id = block[openAI ? "call_id" : "id"] as? String,
              let name = block["name"] as? String else { continue }
        var args: Object?
        if let raw = block["arguments"] as? String {
          args = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? Object
        } else { args = block["input"] as? Object }
        args?.removeValue(forKey: "clip_reports")
        let namespace = block["namespace"] as? String
        let tool = name.hasPrefix("radio.") ? String(name.dropFirst(6)) : name
        var result: Object = ["error": "Check the tool name and arguments."]
        if let args, namespace == nil || namespace == "radio" {
          if reply == options.replies && tool == "listen" {
            result = ["error": "No further requests are available."]
          } else {
            result = try session.perform(tool, args)
          }
        }
        progress.exploration = session.activity
        progress.saved = session.activity.pairs + session.activity.notes
        await report(progress)
        result["responses_remaining"] = options.replies - reply
        if options.replies - reply == 1 && results.isEmpty { result["last_reply"] = lastReply }
        if options.replies - reply == 1 && index == work.last && session.activity.answer.isEmpty
          && session.freshContext == nil {
          result["coverage"] = try session.coverage()
        }
        let value = try Director.json(result)
        await director.transcript?(.result(reply, tool: tool, value: value, object: result))
        let item: Object = openAI ? ["type": "function_call_output", "call_id": id, "output": value]
                                  : ["type": "tool_result", "tool_use_id": id, "content": value]
        results.append((index, item))
      }
      // Complete all writes from this reply, even if the summary came first.
      if !session.activity.answer.isEmpty {
        try session.saveReview(answer: session.activity.answer)
        return progress
      }
      let paused = !openAI && response["stop_reason"] as? String == "pause_turn"
      if results.isEmpty && !paused {
        guard let text = answer.joined(separator: "\n").nonempty else {
          await report(progress)
          throw PlayerIssue("The director returned no answer or library request.")
        }
        progress.exploration?.answer = text
        try session.saveReview(answer: text)
        await report(progress)
        return progress
      }
      if reply == options.replies {
        progress.exploration?.reachedLimit = true
        try session.saveReview(answer: "")
        await report(progress)
        return progress
      }
      if let handoff = session.takeHandoff() {
        try session.refreshGraph()
        turns = [try session.opening(replies: options.replies - reply, handoff: handoff)]
        displayed = 0
      } else if !results.isEmpty {
        let ordered = results.sorted { $0.index < $1.index }.map(\.result)
        if openAI { turns += ordered }
        else { turns.append(["role": "user", "content": ordered]) }
      }
    }
    return progress
  }
}
