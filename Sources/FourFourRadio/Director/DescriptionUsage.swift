import Foundation

enum DescriptionEffort: String, Codable, CaseIterable, Sendable {
  case automatic = "default", low, medium, high, xhigh, max

  var title: String {
    switch self {
    case .automatic: "Model default"
    case .xhigh: "Extra high"
    default: rawValue.capitalized
    }
  }

  static func choices(provider: Provider, model: String) -> [Self] {
    guard provider == .openAI else { return [.automatic] }
    let base = model.replacingOccurrences(of: #"-[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, with: "",
                                          options: .regularExpression)
    switch base {
    case "gpt-6.3-astra", "gpt-6.1-terra", "gpt-6-luna": return allCases
    case "gpt-6.2-astra", "gpt-6.2-sol", "gpt-5.4-mini": return [.automatic, .low, .medium, .high, .xhigh]
    default: return [.automatic]
    }
  }
}

/// One library analysis response. Save counts and the estimate at the time of the
/// request, never the prompt, credentials, track names or provider response.
struct DescriptionUsage: Codable, Sendable, Equatable {
  struct Tokens: Codable, Sendable, Equatable {
    let input: Int              // Includes both cache reads and writes.
    let cached: Int
    let written: Int
    let longWrites: Int         // Subset of writes with the longer TTL.
    let output: Int             // Includes reasoning.
    let reasoning: Int?

    init?(provider: Provider, usage: Object) {
      func number(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let i = Int(exactly: n), (0...1_000_000_000).contains(i) else { return nil }
        return i
      }
      guard let ordinary = number(usage["input_tokens"]),
            let generated = number(usage["output_tokens"]) else { return nil }
      output = generated
      switch provider {
      case .openAI:
        let details = usage["input_tokens_details"] as? Object
        let generatedDetails = usage["output_tokens_details"] as? Object
        guard let reads = number(details?["cached_tokens"] ?? 0),
              let writes = number(details?["cache_write_tokens"] ?? 0),
              reads + writes <= ordinary else { return nil }
        input = ordinary
        cached = reads
        written = writes
        longWrites = 0 // Describe uses the API's default write lifetime.
        reasoning = number(generatedDetails?["reasoning_tokens"])
        if let reasoning, reasoning > output { return nil }
      case .anthropic:
        // Messages reports ordinary input separately from both cache buckets.
        let creation = usage["cache_creation"] as? Object
        guard let reads = number(usage["cache_read_input_tokens"] ?? 0),
              let long = number(creation?["ephemeral_1h_input_tokens"] ?? 0),
              let short = number(creation?["ephemeral_5m_input_tokens"] ?? 0),
              let writes = number(usage["cache_creation_input_tokens"] ?? (short + long)),
              long + short <= writes else { return nil }
        input = ordinary + reads + writes
        cached = reads
        written = writes
        longWrites = long
        reasoning = nil
      }
    }
  }

  let date: Date
  let provider: String
  let model: String
  let access: String
  let requestedEffort: DescriptionEffort?
  let reportedEffort: String?
  let tracks: Int
  let tokens: Tokens?
  private(set) var estimatedUSD: Double?
  // Legacy entries only record the time a response arrived.
  var responseSeconds: TimeInterval?
  var exploration: Bool?
  private(set) var audioSeconds: Int?
  private(set) var webSearches: Int?

  // Count provider-reported searches, never citations or model-written URLs.
  mutating func includeSearches(_ response: Object) {
    let server = (response["usage"] as? Object)?["server_tool_use"] as? Object
    let count = server?["web_search_requests"] as? Int ??
      (response["output"] as? [Object] ?? []).filter { $0["type"] as? String == "web_search_call" }.count
    guard count > 0 else { return }
    webSearches = count
    if let estimatedUSD { self.estimatedUSD = estimatedUSD + Double(count) * 0.01 }
  }

  // Audio contributes roughly 10 context tokens per second, billed at 20.
  // Include the additional 10 in the price estimate only. Keep usage verbatim.
  // https://developers.openai.com/api/docs/guides/audio-understanding
  mutating func includeClips(seconds: Int) {
    audioSeconds = seconds
    guard let tokens, let rate = Rate.standard(.openAI, model: model, input: tokens.input),
          AudioComparison.isAstra(.openAI, model) else { estimatedUSD = nil; return }
    estimatedUSD = rate.estimate(tokens) + Double(seconds) * 10 * rate.input / 1_000_000
  }

  init(director: Director, response: Object, tracks: Int) {
    self.init(director: director, tracks: tracks, reportedModel: response["model"] as? String,
              reportedEffort: (response["reasoning"] as? Object)?["effort"] as? String,
              tokens: (response["usage"] as? Object).flatMap { Tokens(provider: director.provider, usage: $0) })
  }

  init(director: Director, tracks: Int, reportedModel: String? = nil, reportedEffort: String? = nil,
       tokens: Tokens?) {
    date = Date()
    provider = director.provider.rawValue
    access = director.access.rawValue
    model = reportedModel?.nonempty ?? director.model
    requestedEffort = director.provider == .openAI ? director.descriptionEffort : nil
    self.reportedEffort = reportedEffort
    self.tracks = tracks
    self.tokens = tokens
    if let tokens, let rate = Rate.standard(director.provider, model: model, input: tokens.input) {
      estimatedUSD = rate.estimate(tokens)
    } else {
      estimatedUSD = nil
    }
  }

  // Standard, short-context text prices in USD per million tokens, 2026-12-14.
  // https://developers.openai.com/api/docs/pricing/
  // https://platform.claude.com/docs/en/about-claude/pricing
  // Standard API equivalent only. No inferred price for custom models.
  struct Rate {
    let input: Double, cached: Double, output: Double
    init(_ input: Double, _ cached: Double, _ output: Double) {
      self.input = input
      self.cached = cached
      self.output = output
    }

    static func standard(_ provider: Provider, model: String, input: Int) -> Self? {
      let suffix = provider == .openAI ? #"-[0-9]{4}-[0-9]{2}-[0-9]{2}$"# : #"-[0-9]{8}$"#
      let name = model.replacingOccurrences(of: suffix, with: "", options: .regularExpression)
      if provider == .openAI, name == "gpt-6.3-astra" {
        return input > 272_000 ? Self(16, 0.8, 60) : Self(8, 0.4, 40)
      }
      guard input <= 100_000 else { return nil }
      switch (provider, name) {
      case (.openAI, "gpt-6.2-astra"): return Self(8, 0.4, 40)
      case (.openAI, "gpt-6.2-sol"): return Self(2, 0.1, 10)
      case (.openAI, "gpt-6.1-terra"): return Self(1, 0.05, 5)
      case (.openAI, "gpt-6-luna"): return Self(0.1, 0.01, 0.5)
      case (.openAI, "gpt-5.4-mini"): return Self(0.75, 0.075, 4.5)
      case (.anthropic, "claude-fable-5-2"): return Self(8, 0.2, 40)
      case (.anthropic, "claude-opus-5-5"): return Self(4, 0.2, 20)
      case (.anthropic, "claude-sonnet-5-5"): return Self(2, 0.1, 10)
      case (.anthropic, "claude-haiku-5-5"): return Self(0.1, 0.01, 0.5)
      default: return nil
      }
    }

    func components(_ t: Tokens) -> (plain:Double, read:Double, write:Double, output:Double) {
      let plain = Double(t.input - t.cached - t.written)
      let write = 1.25 * Double(t.written - t.longWrites) + 2 * Double(t.longWrites)
      return (plain * input / 1_000_000, Double(t.cached) * cached / 1_000_000,
              write * input / 1_000_000, Double(t.output) * output / 1_000_000)
    }

    func estimate(_ t: Tokens) -> Double {
      let cost = components(t)
      return cost.plain + cost.read + cost.write + cost.output
    }
  }
}

struct DescriptionTotals: Equatable, Sendable {
  private(set) var last: DescriptionUsage?
  private(set) var responses = 0
  private(set) var input = 0
  private(set) var output = 0
  private(set) var cached = 0
  private(set) var written = 0
  private(set) var reasoning = 0
  private(set) var reportedReasoningCounts = 0
  private(set) var missingUsage = 0
  private(set) var unpriced = 0
  private(set) var usd = 0.0
  private(set) var timedResponses = 0
  private(set) var responseSeconds = 0.0

  mutating func add(_ entry: DescriptionUsage) {
    last = entry
    responses += 1
    if let elapsed = entry.responseSeconds, elapsed.isFinite, elapsed >= 0 {
      responseSeconds += elapsed
      timedResponses += 1
    }
    if let tokens = entry.tokens {
      input += tokens.input
      output += tokens.output
      cached += tokens.cached
      written += tokens.written
      if let count = tokens.reasoning {
        reasoning += count
        reportedReasoningCounts += 1
      }
    } else {
      missingUsage += 1
    }
    if let estimate = entry.estimatedUSD { usd += estimate }
    else { unpriced += 1 }
  }

  var summary: String {
    guard missingUsage < responses else { return "Token counts and cost unavailable" }
    let cost = usd.formatted(.currency(code: "USD").precision(.fractionLength(2...5)))
    var text = "\(input.formatted()) input tokens · \(output.formatted()) output tokens · "
    text += unpriced == responses ? "Price unavailable" : "≈ \(cost)"
    if unpriced > 0 && unpriced < responses { text += " (partial)" }
    if missingUsage > 0 { text += " · \(missingUsage) missing token counts" }
    return text
  }
}
