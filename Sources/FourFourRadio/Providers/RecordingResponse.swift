import Foundation

extension Director {
  /// A description batch has one input and one textual result. Keep it separate
  /// from the interactive DJ request, which can issue and resume tool calls.
  func recordingResponse(prompt: String, input: String, effort: DescriptionEffort = .automatic,
                         audio: [Object] = [], researchBudget: DJResearchBudget? = nil,
                         spending: DJSpending? = nil, received: ((Object) throws -> Void)? = nil) async throws -> String {
    var messages: [Object] = [["role": "user", "content": input]]
    if !audio.isEmpty {
      guard canSendClips else { throw PlayerIssue(AudioComparison.requirement) }
      messages[0]["content"] = [["type": "input_text", "text": input] as Object] + audio
    }
    if effort != .automatic && !DescriptionEffort.choices(provider: provider, model: model).contains(effort) {
      throw PlayerIssue("Choose a supported reasoning effort for \(model).")
    }
    let reviewing = spending != nil || researchBudget != nil
    for _ in 0..<(reviewing ? 1 : 5) {
      try Task.checkCancellation()
      var body: Object = ["model": model]
      switch provider {
      case .openAI:
        body["instructions"] = prompt
        body["input"] = messages
        body["store"] = false
        if effort != .automatic { body["reasoning"] = ["effort": effort.rawValue] }
        if access == .account { body["stream"] = true }
      case .anthropic:
        body["system"] = prompt
        body["messages"] = messages
        body["max_tokens"] = 4096
      }
      let result = try await request(body, researchBudget: researchBudget, spending: spending,
                                     review: reviewing, received: received)
      let blocks: [Object]
      switch provider {
      case .openAI:
        blocks = (result["output"] as? [Object] ?? [])
          .filter { $0["type"] as? String == "message" && $0["phase"] as? String != "commentary" }
          .flatMap { $0["content"] as? [Object] ?? [] }
          .filter { $0["type"] as? String == "output_text" }
      case .anthropic:
        let content = result["content"] as? [Object] ?? []
        if result["stop_reason"] as? String == "pause_turn" {
          messages.append(["role": "assistant", "content": content])
          continue
        }
        blocks = content.filter { $0["type"] as? String == "text" }
      }
      return blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
    }
    throw PlayerIssue("The provider did not finish describing these recordings in time.")
  }
}
