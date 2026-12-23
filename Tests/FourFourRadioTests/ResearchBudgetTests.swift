import Foundation
import Testing
@testable import FourFourRadio

@MainActor struct ResearchBudgetTests {
  private func task(_ count: Int = 6) throws -> DJTurn.FollowUp {
    try #require(DJTurn.FollowUp(["seconds":2, "purpose":"Compare two sets of piano tracks.",
                                 "suggested_requests":count] as Object))
  }

  private func waitForQuestion(_ budget: DJResearchBudget) async throws -> DJResearchBudget.Question {
    let deadline = ContinuousClock.now + .seconds(2)
    while budget.question == nil, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    return try #require(budget.question)
  }

  @Test func askBeforeTheFirstRequestThenResumeTheSameToolLoopBeyondEightCalls() async throws {
    let budget = DJResearchBudget()
    var director = Director(provider:.openAI, model:"fixture", key:"test", web:false)
    let visit = try task()
    var sent = 0
    director.transport = { request in
      sent += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let turns = try #require(body["input"] as? [Object])
      let ledger = turns.compactMap { $0["call_id"] as? String }
      // Each completed request still has its one tool call and corresponding result.
      #expect(ledger.count == (sent - 1) * 2)
      let output: [Object] = sent == 11
        ? [["type":"function_call", "name":"reply", "call_id":"last", "arguments":"{}"]]
        : [["type":"function_call", "name":"browse_library", "call_id":"lookup\(sent)",
            "arguments":try Director.json(["field":"artist","offset":sent] as Object)]]
      return (try JSONSerialization.data(withJSONObject:["output":output]),
              HTTPURLResponse(url: request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let run = Task {
      try await director.select(catalog: Catalog([]), instructions: [], notes: "", history: [],
        current:nil, excluded:[], listenerTurn:false, dj: DJTurn(messages:[], playing:true,
          requestLimit:8, followUp:visit, canSchedule:true, research:budget))
    }
    defer { run.cancel() }
    let initial = try await waitForQuestion(budget)
    #expect(!initial.renewing && initial.suggested == 6 && sent == 0)
    #expect(budget.approve(2, for:initial.id))
    let renewal = try await waitForQuestion(budget)
    #expect(renewal.renewing && renewal.id != initial.id && sent == 2)
    #expect(!budget.approve(99, for:initial.id))
    #expect(!budget.approve(0, for:renewal.id))
    #expect(budget.remaining == 0 && budget.used == 2)
    #expect(budget.approve(10, for:renewal.id))
    let result = try await run.value
    #expect(result.replyOnly && sent == 11)
    #expect(budget.question == nil && budget.used == 11 && budget.remaining == 1)
  }

  @Test func refusalAndCancellationCannotReleaseAWaitingCall() async throws {
    let budget = DJResearchBudget()
    let visit = try task()
    for decline in [true,false] {
      budget.reset()
      let run = Task {
        try await budget.waitForApproval(visit)
        try budget.debit()
      }
      let prompt = try await waitForQuestion(budget)
      if decline { budget.stop() } else { run.cancel() }
      do {
        try await run.value
        Issue.record("The provider should still be blocked.")
      } catch is CancellationError {}
      #expect(budget.remaining == 0 && budget.used == 0 && budget.question == nil)
      #expect(!budget.approve(10, for:prompt.id))
      if decline {
        budget.propose(visit)
        #expect(budget.disabled && budget.question == nil)
        budget.allowQuestions()
        budget.propose(visit)
        #expect(budget.question?.id != nil && budget.remaining == 0)
      }
    }
  }

  @Test func dispatchIsChargedEvenWhenTheProviderFails() async throws {
    let budget = DJResearchBudget()
    budget.propose(try task())
    let question = try #require(budget.question)
    #expect(budget.approve(1, for:question.id))
    var director = Director(provider:.openAI,model:"test",key:"test",web:false)
    var attempts = 0
    director.transport = { _ in
      attempts += 1
      throw URLError(.timedOut)
    }
    do { _ = try await director.request([:], researchBudget:budget) }
    catch let error as URLError { #expect(error.code == .timedOut) }
    do { _ = try await director.request([:], researchBudget:budget) }
    catch is CancellationError {}
    #expect(attempts == 1 && budget.used == 1 && budget.remaining == 0)
  }

  @Test func dollarsAreAQuoteAndNeverGrantPermission() throws {
    let budget = DJResearchBudget()
    let visit = try task()
    var director = Director(provider:.openAI, model:"gpt-6.3-astra", key:"test", web:false)
    let response: Object = ["usage":["input_tokens":12500,"output_tokens":0]]
    budget.record(.init(director:director,response:response,tracks:0))
    budget.propose(visit)
    let initial = try #require(budget.question)
    #expect(initial.estimate(5) != nil)
    #expect(budget.interpret("$1.00") == .quote)
    #expect(budget.remaining == 0 && budget.question?.suggested == 10)
    #expect(!budget.approve(6, for:initial.id))
    #expect(budget.interpret("allow 3 requests") == .allow(3))
    #expect(budget.interpret("play 3 more songs") == .other)
    #expect(budget.interpret("not now") == .decline)
    budget.reset()
    director.access = .account
    budget.record(.init(director:director,response:response,tracks:0))
    budget.propose(visit)
    #expect(budget.question?.averageUSD == nil)
    #expect(budget.interpret("$1.00") == .quote && budget.question?.hint != nil)
    #expect(budget.remaining == 0)
  }

  @Test func modelChangesAndRelaunchNeverCarryOverPermission() throws {
    let suite = "radio-permission-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:suite))
    defaults.set(true,forKey:"folderMode")
    defer { defaults.removePersistentDomain(forName:suite) }
    let station = Station(defaults:defaults)
    let budget = station.researchBudget
    budget.propose(try task())
    station.send("12")
    #expect(budget.remaining == 12 && station.lines.isEmpty)
    #expect(Station(defaults:defaults).researchBudget.remaining == 0)
    station.applyModel(provider:.anthropic,access:.apiKey,profile:"",model:"fixture",key:"test",remember:false)
    #expect(budget.remaining == 0 && budget.question == nil)
    budget.propose(try task())
    station.send("yes")
    #expect(budget.remaining == 6)
    station.resetSession()
    #expect(budget.remaining == 0)
  }
}
