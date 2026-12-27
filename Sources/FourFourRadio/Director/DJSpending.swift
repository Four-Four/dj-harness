import Combine
import Foundation

/// A rolling estimate for all playback DJ calls on this Mac. Direct requests,
/// queue changes and optional research spend the same balance. The separate
/// request-count permission remains available for plans and unpriced models.
@MainActor final class DJSpending: ObservableObject {
  enum Policy: String, CaseIterable {
    case local, background, radio, discovery, extended, tenDollars, twentyDollars, thirtyDollars, manual
    var limit: Double? {
      switch self {
      case .local: 0
      case .background: 0.25
      case .radio: 0.75
      case .discovery: 2
      case .extended: 5
      case .tenDollars: 10
      case .twentyDollars: 20
      case .thirtyDollars: 30
      case .manual: nil
      }
    }
    var label: String {
      switch self {
      case .local: "Local only · $0"
      case .manual: "Ask for research · No hourly limit"
      default: DJSpending.usd(limit ?? 0) + " / hour"
      }
    }
  }

  struct Exhausted: LocalizedError {
    var errorDescription: String? {
      "The next DJ request may exceed the hourly budget. Local playback can continue. Change the budget in Settings → AI model."
    }
  }

  private struct Entry: Codable {
    let id: UUID
    let date: Date
    var amount: Double
    var pending: Bool
  }
  private let defaults: UserDefaults
  private let clock: () -> Date
  private static let key = "playbackDJCharges.v1"
  private static let policyKey = "playbackDJBilling"
  private var entries: [Entry]
  @Published private(set) var policy: Policy
  @Published private(set) var priced = false
  @Published private(set) var spent = 0.0
  @Published private(set) var paused = false
  private var rate: DescriptionUsage.Rate?
  private var expires: Date? { entries.first?.date.addingTimeInterval(3600) }
  var metered: Bool { policy == .local || (priced && policy.limit != nil) }
  var available: Double { max(0, (policy.limit ?? 0) - spent) }
  var finishSoon: Bool {
    guard let rate else { return true }
    // Alert the DJ when another cold start could use the remaining funds.
    return available < (12000 * rate.input * 1.25 + 1000 * rate.output) / 1_000_000
  }
  var mayStart: Bool { !metered || (policy != .local && !paused && available > 0) }
  var status: String {
    if policy == .local { return "Local playback only" }
    if !metered { return "Research by request count" }
    let total = Self.usd(spent) + " of " + Self.usd(policy.limit ?? 0) + " · last hour"
    return total + (entries.contains(where: \.pending) ? " · includes reserves" : "")
  }
  var renewal: String? {
    guard metered, policy != .local, !mayStart, let expires else { return nil }
    return "Next credit around " + expires.formatted(date: .omitted, time: .shortened)
  }
  nonisolated static func usd(_ value: Double) -> String { String(format: "$%.2f", value) }

  init(_ defaults: UserDefaults, clock: @escaping () -> Date = Date.init) {
    self.defaults = defaults
    self.clock = clock
    policy = Policy(rawValue: defaults.string(forKey: Self.policyKey) ?? "") ?? .discovery
    entries = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    refresh()
    spent = entries.reduce(0) { $0 + $1.amount }
  }

  func configure(_ provider: Provider, _ model: String, _ access: DirectorAccess) {
    rate = access == .apiKey ? DescriptionUsage.Rate.standard(provider, model: model, input: 1) : nil
    priced = rate != nil
    paused = false
  }

  func set(_ newValue: Policy) {
    policy = newValue
    defaults.set(newValue.rawValue, forKey: Self.policyKey)
    paused = false
    refresh()
  }

  func refresh() {
    guard let expires, expires <= clock() else { return }
    let cutoff = clock().addingTimeInterval(-3600)
    entries.removeAll { $0.date <= cutoff }
    paused = false
    save()
  }

  private func save() {
    spent = entries.reduce(0) { $0 + $1.amount }
    if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: Self.key) }
  }

  func context() -> Object {
    refresh()
    var info: Object = ["rolling_hour_usd": policy.limit ?? 0, "remaining_usd": rounded(available)]
    let recent = entries.filter { !$0.pending }.suffix(12)
    if !recent.isEmpty {
      info["mean_recent_request_usd"] = rounded(recent.reduce(0) { $0 + $1.amount } / Double(recent.count))
    }
    if let expires { info["next_credit_seconds"] = max(0, Int(expires.timeIntervalSince(clock()))) }
    if let rate {
      info["usd_per_1000_tokens"] = ["new_input":rate.input / 1000, "cache_write":rate.input * 1.25 / 1000,
                                    "cache_read":rate.cached / 1000, "output":rate.output / 1000]
      info["web_search_usd"] = 0.01
      info["audio_second_usd_approx"] = 20 * rate.input / 1_000_000
    }
    return info
  }

  private func rounded(_ value: Double) -> Double { (value * 100000).rounded() / 100000 }

  // Reserve before dispatch, including on retries. The provider reports actual
  // token counts only afterwards. Never refund an ambiguous network failure.
  func reserve(inputBytes: Int, audioSeconds: Int, web: Bool, provider: Provider,
               model: String, review: Bool = false) throws -> (id: UUID, outputLimit: Int) {
    try Task.checkCancellation()
    refresh()
    let tokens = max(1, inputBytes / 3 + 20 * audioSeconds)
    guard metered, mayStart, let rate = DescriptionUsage.Rate.standard(provider, model: model, input: tokens)
    else { throw Exhausted() }
    let input = Double(tokens) * rate.input * 1.25 / 1_000_000 + (web ? 0.01 : 0)
    let output = rate.output / 1_000_000
    // Optional reviews leave credit for the decks. Declining one must not
    // pause playback requests that would still fit the remaining balance.
    let keep = review ? min(0.25, (policy.limit ?? 0) * 0.3) : 0
    let maximum = Int(min(review ? 3072 : 8192, max(0, (available - input - keep) / output)))
    guard maximum >= (review ? 1536 : 512) else {
      // A very large context can fail even with an empty ledger. A fresh,
      // smaller listener request is still possible in that case.
      if !review && !entries.isEmpty && finishSoon { paused = true }
      throw Exhausted()
    }
    let id = UUID()
    entries.append(Entry(id: id, date: clock(), amount: input + Double(min(maximum, 1024)) * output, pending: true))
    save()
    return (id, maximum)
  }

  func settle(_ id: UUID, usage: DescriptionUsage) {
    guard let amount = usage.estimatedUSD, amount.isFinite, amount >= 0,
          let index = entries.firstIndex(where: { $0.id == id && $0.pending }) else { return }
    entries[index].amount = amount
    entries[index].pending = false
    save()
  }
}
