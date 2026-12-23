import Foundation

struct ChatModel: Identifiable, Equatable {
  let id: String
  let name: String
  static func list(
    token: String,
    transport: (URLRequest) async throws -> (Data, URLResponse) = {
      try await AccountHTTP.session.data(for: $0)
    }
  ) async throws -> [Self] {
    var req = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!, timeoutInterval: 30)
    Provider.openAI.authenticate(&req, key: token, access: .account)
    let (data, response) = try await transport(req)
    guard (response as? HTTPURLResponse)?.statusCode == 200,
      let obj = try JSONSerialization.jsonObject(with: data) as? Object,
      let rows = obj["models"] as? [Object]
    else {
      throw PlayerIssue("Could not load models for this ChatGPT account. Check access in Settings.")
    }
    let models = rows.compactMap { row -> Self? in
      guard row["visibility"] as? String == "list", let id = row["slug"] as? String, !id.isEmpty
      else { return nil }
      return Self(id: id, name: row["display_name"] as? String ?? id)
    }
    guard !models.isEmpty else {
      throw PlayerIssue("This ChatGPT account returned no eligible models.")
    }
    return models
  }
}

struct PlanFailure: LocalizedError {
  let code: String
  let parameter: String
  let reportedTokens: DescriptionUsage.Tokens?
  init(_ error: Object, usage: Object? = nil) {
    reportedTokens = usage.flatMap { DescriptionUsage.Tokens(provider: .openAI, usage: $0) }
    // Retain machine-readable identifiers. Provider messages can echo input.
    func identifier(_ key: String) -> String {
      let value = error[key] as? String ?? ""
      return String(
        value.prefix(120).filter {
          $0.isASCII && ($0.isLetter || $0.isNumber || "_-.[]".contains($0))
        })
    }
    code = identifier("code")
    parameter = identifier("param")
  }
  var errorDescription: String? {
    switch code {
    case "subscription_sharing_usage_limit_exceeded":
      return
        "OpenAI reports a ChatGPT usage limit for this app or plan. Open Manage usage to check the limit."
    case "subscription_sharing_unsupported_capability":
      if parameter.contains("audio") { return AudioComparison.requirement }
      let field = parameter.isEmpty ? "a requested feature" : "the request field " + parameter
      return "Your ChatGPT plan connection does not support " + field + "."
    case "subscription_sharing_usage_unavailable":
      return "OpenAI could not check ChatGPT usage. Try again later."
    default:
      return "OpenAI could not complete the request" + (code.isEmpty ? "." : " (\(code)).")
    }
  }
  func concernsWebTool(at index: Int) -> Bool {
    guard code == "subscription_sharing_unsupported_capability" else { return false }
    return parameter == "web_search"
      || ["tools[\(index)]", "tools.\(index)"].contains {
        parameter == $0 || parameter.hasPrefix($0 + ".")
      }
  }
}

struct AccountStream {
  private var finishedItems: [Int: Object] = [:]
  mutating func terminal(_ line: String) throws -> Data? {
    guard line.hasPrefix("data:") else { return nil }
    let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
    guard payload != "[DONE]", !payload.isEmpty else { return nil }
    guard let event = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? Object else {
      throw PlayerIssue("Invalid ChatGPT stream event.")
    }
    let response = event["response"] as? Object
    switch event["type"] as? String {
    case "response.output_item.done":
      if let index = event["output_index"] as? Int, index >= 0, let item = event["item"] as? Object
      {
        finishedItems[index] = item
      }
      return nil
    case "response.completed":
      guard var response, response["status"] as? String == "completed" else {
        throw PlayerIssue("Incomplete ChatGPT response.")
      }
      var output = response["output"] as? [Object] ?? []
      // Completed items can arrive separately from the final response. Keep
      // their output order and use the final representation when both exist.
      for (index, item) in finishedItems.sorted(by: { $0.key < $1.key }) {
        let present = output.contains { other in
          ["id", "call_id"].contains { key in
            guard let id = item[key] as? String else { return false }
            return other[key] as? String == id
          } || NSDictionary(dictionary: item).isEqual(to: other)
        }
        if !present { output.insert(item, at: min(index, output.count)) }
      }
      if !finishedItems.isEmpty { response["output"] = output }
      guard response["output"] is [Object] else {
        throw PlayerIssue("ChatGPT completed without an output list.")
      }
      return try JSONSerialization.data(withJSONObject: response)
    case "response.failed", "response.incomplete", "error":
      throw PlanFailure(
        response?["error"] as? Object ?? event["error"] as? Object
          ?? response?["incomplete_details"] as? Object ?? event, usage: response?["usage"] as? Object)
    default: return nil
    }
  }
  static func send(_ req: URLRequest) async throws -> (Data, URLResponse) {
    let (bytes, response) = try await AccountHTTP.session.bytes(for: req)
    guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status)
    else {
      var body = Data()
      for try await byte in bytes {
        if body.count == 16384 { break }
        body.append(byte)
      }
      return (body, response)
    }
    var stream = AccountStream()
    for try await line in bytes.lines {
      try Task.checkCancellation()
      if let done = try stream.terminal(line) { return (done, response) }
    }
    throw PlayerIssue("The ChatGPT connection ended before the selection finished.", transientConnection: true)
  }
}
