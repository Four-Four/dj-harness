// SPDX-License-Identifier: MIT
import Foundation

/// One budget policy for the initial request, retries, research and refills.
struct SelectionBudget {
  let spending: DJSpending?
  let budget: DJResearchBudget?
  let roundLimit: Int
  private let dj: DJTurn?

  init(dj: DJTurn?, listenerTurn: Bool) {
    self.dj = dj
    spending = dj?.spending
    let compact = spending != nil
    // Scheduled work draws from the listener's balance, including web
    // fallback and tool continuations. Metered messages use the hourly
    // balance. Refills retain a short deadline to protect the queue.
    budget = dj?.followUp == nil || compact ? nil : dj?.research
    roundLimit = budget != nil || (compact && (listenerTurn || dj?.followUp != nil)) ? Int.max
      : (dj.map { min(200, max(2, $0.requestLimit)) } ?? 8)
  }

  func authorize() async throws {
    if let visit = dj?.followUp, spending == nil {
      guard let budget else { throw CancellationError() }
      try await budget.waitForApproval(visit)
    }
  }

  func describe(in context: inout Object, completed: Int = 0) async {
    if let budget {
      context["research_requests_left"] = await budget.remaining
    } else if dj != nil && roundLimit != Int.max { context["requests_available"] = roundLimit - completed }
    if completed > 0, let spending { context["dj_budget"] = await spending.context() }
  }

  func reminders(round: Int, resumingServerTurn: Bool) async throws -> [Object] {
    var turns = [Object]()
    if let visit = dj?.followUp, let budget, await budget.remaining == 0 {
      try await budget.waitForApproval(visit)
      let count = await budget.remaining
      turns.append(["role": "user", "content": "The listener approved \(count) additional background research requests. Continue the same task."])
    }
    if let budget, await budget.remaining == 1 {
      turns.append(["role": "user", "content": "One approved request remains including this one. Save useful results and finish with reply or choose_tracks."])
    }
    // Leave room to choose, and stop repeating searches over the same candidates.
    if round > 1, !resumingServerTurn, await spending?.finishSoon == true {
      turns.append(["role":"user", "content":"Funds are low. A larger request may be declined. Consider saving progress and completing this turn now."])
    }
    return turns
  }

  func balance(after round: Int, usageTotal: DescriptionTotals) async -> Object? {
    if let spending, round < roundLimit {
      let remaining = await spending.available
      let cost = usageTotal.last?.estimatedUSD.map { String(format: "%.4f", $0) } ?? "unreported"
      let update = String(format: "DJ budget USD left %.4f. Last request USD ", remaining) + cost
      return ["role":"user", "content":update]
    }
    return nil
  }
}
