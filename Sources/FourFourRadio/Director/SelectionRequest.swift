// SPDX-License-Identifier: MIT
import Foundation

extension SelectionSession {
  struct ModelReply {
    let blocks: [Object]
    let paused: Bool
    let tools: [Object]
  }

  struct Round {
    let number: Int
    let finish: Bool
    let allowed: Set<String>?
  }

  func policy(for round: Int) -> Round {
    let finish =
      round == roundLimit || repeatedSearches >= 2 || (missingToolCall && !seen.isEmpty)
    let searchOnly = !finish && seen.isEmpty && missingToolCall
    let allowed: Set<String>? =
      finish
      ? (dj == nil ? ["choose_tracks"] : ["choose_tracks", "reply", "save_handoff", "save_note", "connect_tracks", "handwritten_set_notes"])
      : (searchOnly ? ["list_tracks", "search_library", "browse_library", "explore_connections", "recall_notes", "save_note", "find_passages"] : nil)
    return Round(number:round,finish:finish,allowed:allowed)
  }

  /// Freeze the tool definitions for signed or cached conversations.
  func fixedSchema() -> [Object]? {
  // Claude signs thinking against the original tools, system and message prefix.
  // Keep that schema for the whole selection. Enforce each round's allowed
  // local calls at dispatch, and append the closing instruction to messages.
  let audioEnabled = clipBudget > 0
  return director.provider == .anthropic || director.usesAstraCache
    ? director.tools(allowed: nil, includeWeb: director.web, hasMemory: memory != nil, playbackAudio: audioEnabled, mixPoints: mixPoints,
            dj: dj, listener: listenerTurn) : nil
  }

  /// Nil indicates a web capability refusal. Continue locally and never
  /// expose an undelivered audio take to a subsequent playback decision.
  func exchange(_ policy: Round, fixedTools: [Object]?, audioEnabled: Bool) async throws -> ModelReply? {
    // Suspend just the provider exchange. Dispatch and its side effects have
    // already finished for preceding rounds and must never run twice.
    var retry = false
    while true {
      let hadAudio = !pendingClips.isEmpty
      do {
        return try await attempt(policy, fixedTools: fixedTools, audioEnabled: audioEnabled, retry: retry)
      } catch {
        try Task.checkCancellation()
        guard let connection = dj?.connection, LibraryExploration.canRetry(error) else { throw error }
        let offline = !retry && (error as? URLError)?.code == .notConnectedToInternet
        await director.transcript?(.init(policy.number, RadioIdentity.title, "Connection interrupted",
          offline ? "Waiting for the network." : "Waiting for Reconnect."))
        try await connection.wait(offline: offline)
        try await limits.authorize()
        try Task.checkCancellation()
        // Lost responses are ambiguous. The provider may have charged for
        // the audio. Only a confirmed response makes a take available.
        if hadAudio {
          auditions = delivered
          _ = research?.takeClips()
          turns.append(["role":"user", "content":"Audio delivery was interrupted. Do not claim you heard those clips. Request fresh audio if needed. \(clipBudget) seconds left."])
        }
        if !retry && !resumingServerTurn && (opened || dj?.playing == true) {
          turns.append(["role":"user", "content":"The connection was interrupted while the set was running. Check deck_status before making time-sensitive changes."])
        }
        retry = true
      }
    }
  }

  private func attempt(_ policy: Round, fixedTools: [Object]?, audioEnabled: Bool, retry: Bool) async throws -> ModelReply? {
    let round = policy.number, allowed = policy.allowed, finish = policy.finish
    let includeWeb = webAvailable && allowed == nil
    var sessionTools = fixedTools ?? director.tools(allowed: allowed, includeWeb: includeWeb,
      hasMemory: memory != nil, playbackAudio: clipBudget > 0, mixPoints: mixPoints, dj: dj, listener: listenerTurn,
      hasAuditions: !auditions.isEmpty)
    if director.usesAstraCache && !webAvailable { sessionTools.removeAll { $0["type"] as? String == "web_search" } }
    if finish && !resumingServerTurn && !retry {
      turns.append([
        "role": "user",
        "content":
          review != nil ? "Last request for this review. Report your observations with reply or plain text." :
          dj != nil ? "Last request for this turn. Finish now with a text answer, reply or choose_tracks." :
          "Call only choose_tracks now, using eligible IDs already supplied. If none fits the direction, use an empty list and explain why.",
      ])
    }
    let batch = try AudioComparison.Batch(pendingClips, turn: round)
    let inputs = batch.inputs(after: turns)
    pendingClips.removeAll()
    var body: Object = ["model": director.model, "tools": sessionTools]
    if director.provider == .openAI {
      body["instructions"] = brief
      body["input"] = inputs
      if dj != nil, director.descriptionEffort != .automatic { body["reasoning"] = ["effort": director.descriptionEffort.rawValue] }
      if director.usesAstraCache {
        if dj != nil { body["parallel_tool_calls"] = true }
        body["tool_choice"] = AstraPrompt.choice(sessionTools, allowed: allowed,
          exhausted: audioEnabled && clipBudget == 0, required: allowed != nil && dj == nil)
      } else if allowed != nil && dj == nil { body["tool_choice"] = "required" }
      body["store"] = false
      if director.access == .account { body["stream"] = true }
      body["include"] =
        includeWeb
        ? ["reasoning.encrypted_content", "web_search_call.action.sources"]
        : ["reasoning.encrypted_content"]
    } else {
      body["messages"] = turns
      body["system"] = brief
      body["max_tokens"] = 8192
    }
    await director.showRequest(body, turn: round, newInputs: inputs[displayed...])
    if director.usesAstraCache { AstraPrompt.prepare(&body, splitOpening: splitOpening) }
    displayed = turns.count
    let object: Object
    do {
      let began = SuspendingClock.now
      let sentSeconds = batch.seconds
      object = try await director.request(body, researchBudget: limits.budget, spending: limits.spending, audioSeconds: sentSeconds) { [self] response in
        guard dj != nil else { return }
        var usage = DescriptionUsage(director: director, response: response, tracks: seen.count)
        let elapsed = began.duration(to: .now).components
        usage.responseSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        if sentSeconds > 0 { usage.includeClips(seconds: sentSeconds) }
        usage.includeSearches(response)
        usageTotal.add(usage)
        do { try memory?.recordUsage(usage) }
        catch { memoryIssue = error.localizedDescription }
      }
      if let ledger = dj?.research, let usage = usageTotal.last { await ledger.record(usage) }
      if dj != nil, let usage = usageTotal.last {
        await director.transcript?(.init(round, RadioIdentity.title, "Usage this turn · API estimate", usageTotal.summary, usage: usage))
      }
    } catch let error as PlanFailure
      where director.provider == .openAI && includeWeb && error.concernsWebTool(at: sessionTools.count - 1)
    {
      webAvailable = false
      // The rejected request consumed its audio allowance. Never resend the
      // clips or offer a take the model did not receive.
      auditions = delivered
      _ = research?.takeClips()
      turns.append([
        "role": "user",
        "content":
          "Web search is unavailable for this account or model. Continue with the local library and explain any external facts you could not verify.",
      ])
      return nil
    }
    try Task.checkCancellation()
    delivered = auditions
    research?.receivedReply()
    let blocks = object[director.provider == .openAI ? "output" : "content"] as? [Object] ?? []
    if director.provider == .openAI {
      if let dj, review == nil, batch.seconds > 0 {
        batch.reportHandoffs(blocks,to:dj.sampleBank.recent.monitor)
      }
      if dj != nil, batch.seconds > 0, let memory {
        do { try batch.remember(blocks, in: memory); noteCount = max(1, noteCount) }
        catch { memoryIssue = error.localizedDescription }
      }
      await batch.log(blocks, turn: round, to: director.transcript)
      turns += batch.history
      displayed = turns.count
      turns += blocks
    } else {
      turns.append(["role": "assistant", "content": blocks])
    }
    return ModelReply(blocks:blocks,paused:object["stop_reason"] as? String == "pause_turn",tools:sessionTools)
  }

  func toolOutput(_ call: String, _ answer: String) -> Object {
    director.provider == .openAI
      ? ["type": "function_call_output", "call_id": call, "output": answer]
      : ["type": "tool_result", "tool_use_id": call, "content": answer]
  }
}
