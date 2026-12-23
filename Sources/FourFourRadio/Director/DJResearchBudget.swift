import Combine
import Foundation

/// One listener-granted balance for optional DJ work. Never serialized or
/// inferred from the transcript, an account balance or a tool response.
@MainActor final class DJResearchBudget: ObservableObject {
  struct Question: Identifiable, Equatable {
    let id = UUID()
    let purpose: String
    let suggested: Int
    let renewing: Bool
    let averageUSD: Double?
    var hint: String?

    func estimate(_ count: Int) -> String? {
      guard let averageUSD else { return nil }
      return (averageUSD * Double(count)).formatted(.currency(code: "USD").precision(.fractionLength(2...4)))
    }
  }

  @Published private(set) var question: Question?
  @Published private(set) var remaining = 0
  @Published private(set) var disabled = false
  @Published private(set) var used = 0
  private var prices: [Double] = []
  private var waiting: (id: UUID, continuation: CheckedContinuation<Void, Error>)?

  func record(_ sample: DescriptionUsage) {
    // A subscription's API equivalent is not a charge to the listener.
    guard sample.access == DirectorAccess.apiKey.rawValue, let cost = sample.estimatedUSD,
          cost > 0, cost.isFinite else {
      prices.removeAll()
      return
    }
    prices.append(cost)
    if prices.count > 10 { prices.removeFirst() }
  }

  func propose(_ task: DJTurn.FollowUp) {
    guard remaining == 0, !disabled, question == nil else { return }
    let mean = prices.isEmpty ? nil : prices.reduce(0, +) / Double(prices.count)
    question = Question(purpose: task.purpose, suggested: task.suggestedRequests,
                        renewing: used > 0, averageUSD: mean)
  }

  // Wait inside the same tool conversation. No listings, notes or audio
  // need to be requested again just because an allowance ran out.
  func waitForApproval(_ task: DJTurn.FollowUp) async throws {
    try Task.checkCancellation()
    guard !disabled else { throw CancellationError() }
    guard remaining == 0 else { return }
    propose(task)
    guard let id = question?.id, waiting == nil else { throw CancellationError() }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        waiting = (id, continuation)
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        if self?.waiting?.id == id { self?.withdraw() }
      }
    }
    try Task.checkCancellation()
  }

  // Charge attempts at dispatch, including failed requests and retries.
  func debit() throws {
    try Task.checkCancellation()
    guard !disabled, remaining > 0 else { throw CancellationError() }
    remaining -= 1
    used += 1
  }

  @discardableResult
  func approve(_ count: Int, for id: UUID) -> Bool {
    guard question?.id == id, count > 0, count <= Int.max - used, !disabled else { return false }
    remaining = count
    question = nil
    let pending = waiting
    waiting = nil
    pending?.continuation.resume()
    return true
  }

  func withdraw() {
    question = nil
    let pending = waiting
    waiting = nil
    pending?.continuation.resume(throwing: CancellationError())
  }

  func stop() {
    withdraw()
    remaining = 0
    disabled = true
  }

  func allowQuestions() { disabled = false }

  func reset() {
    withdraw()
    remaining = 0
    used = 0
    disabled = false
    prices.removeAll()
  }

  // Only a direct, unambiguous reply to a visible permission question can
  // authorize spending. Dollar amounts yield a quote that needs confirmation.
  enum Answer: Equatable { case allow(Int), decline, quote, other }

  func interpret(_ message: String, mixQuestionOpen: Bool = false) -> Answer {
    guard var prompt = question else { return .other }
    let text = message.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
    // "Yes" or "16" can answer a question about overlap length. In that
    // case only an explicit request count or the permission buttons can spend.
    if mixQuestionOpen && !(text.hasPrefix("$") || text.hasSuffix(" requests") || text.hasSuffix(" request")) {
      return .other
    }
    switch text {
    case "no", "no thanks", "no thank you", "not now", "stop", "decline", "cancel", "0": return .decline
    case "yes", "allow", "yes please", "ok", "okay": return .allow(prompt.suggested)
    default: break
    }
    if let value = text.wholeMatch(of: #/\$\s*([0-9]+(?:\.[0-9]+)?)/#) {
      if let price = prompt.averageUSD, let dollars = Double(value.1),
         let count = Int(exactly: (dollars / price).rounded(.down)), count > 0, count <= Int.max - used {
        prompt = Question(purpose: prompt.purpose, suggested: count, renewing: prompt.renewing, averageUSD: price,
                          hint: "Actual charges can vary. Confirm the request count to continue.")
      } else {
        prompt.hint = "No reliable request count for that amount. Enter a number of requests."
      }
      question = prompt
      return .quote
    }
    if let value = text.wholeMatch(of: #/(?:allow |approve |up to )?([0-9]+)(?: (?:more )?(?:model )?requests?)?/#) {
      guard let count = Int(value.1), count <= Int.max - used else {
        prompt.hint = "Enter a smaller number of requests."
        question = prompt
        return .quote
      }
      return count == 0 ? .decline : .allow(count)
    }
    return .other
  }
}
