import Foundation

extension Director {
  func request(_ body: Object, researchBudget: DJResearchBudget? = nil, spending: DJSpending? = nil,
               audioSeconds: Int = 0, review: Bool = false, received: ((Object) throws -> Void)? = nil) async throws -> Object {
    try Task.checkCancellation()
    // Reject unsupported audio at the transport boundary.
    if !canSendClips, let inputs = body["input"] as? [Object], inputs.contains(where: { item in
      item["type"] as? String == "input_audio" ||
        (item["content"] as? [Object])?.contains { $0["type"] as? String == "input_audio" } == true
    }) {
      throw PlayerIssue(AudioComparison.requirement)
    }
    var req = URLRequest(url: provider.endpoint, timeoutInterval: 180)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let credential: String
    if access == .account {
      guard let accountToken else { throw PlayerIssue("Connect your account in Settings.") }
      credential = try await accountToken()
    } else {
      credential = key
    }
    try Task.checkCancellation()
    provider.authenticate(&req, key: credential, access: access)
    req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
    var reservation: UUID?
    if let spending {
      // PCM is exactly 64,000 base64 bytes per second. Price it by time.
      let bytes = max(0, (req.httpBody?.count ?? 0) - audioSeconds * 64000)
      let hold = try await spending.reserve(inputBytes: bytes, audioSeconds: audioSeconds,
        web: web && !review, provider: provider, model: model, review: review)
      reservation = hold.id
      var limited = body
      limited[provider == .openAI ? "max_output_tokens" : "max_tokens"] = hold.outputLimit
      req.httpBody = try JSONSerialization.data(withJSONObject: limited, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    let send = access == .account && provider == .openAI ? streamTransport : transport
    try await researchBudget?.debit()
    let (data, response) = try await send(req)
    if access == .account && provider == .openAI, let http = response as? HTTPURLResponse,
      http.statusCode >= 400, ![502, 503, 504].contains(http.statusCode),
      let dict = try? JSONSerialization.jsonObject(with: data) as? Object,
      let error = dict["error"] as? Object, let code = error["code"] as? String, !code.isEmpty
    {
      throw PlanFailure(error)
    }
    let object = (try? JSONSerialization.jsonObject(with: data)) as? Object ?? [:]
    if let reservation, let spending {
      var usage = DescriptionUsage(director: self, response: object, tracks: 0)
      if audioSeconds > 0 { usage.includeClips(seconds: audioSeconds) }
      usage.includeSearches(object)
      await spending.settle(reservation, usage: usage)
    }
    if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
      // Account for a completed response even when Stop races its arrival.
      try received?(object)
    }
    try Task.checkCancellation()
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      let code = (response as? HTTPURLResponse)?.statusCode ?? 0
      let message = (object["error"] as? Object)?["message"] as? String ?? "Request failed."
      throw PlayerIssue(
        "\(provider.rawValue) \(code): "
          + String(message.replacingOccurrences(of: credential, with: "[credential]").prefix(400)),
        transientConnection: [502, 503, 504].contains(code)
      )
    }
    return object
  }
}
