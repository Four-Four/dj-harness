import AppKit
import SwiftUI
import Testing
@testable import FourFourRadio

struct OpeningPlanTests {
  private var director: Director {
    Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
  }

  @Test func reportsOnlyObservedWorkAndDoesNotGuessOnQuestions() {
    let now = Date()
    var plan = OpeningPlan(started:now,profile:.init(director),previous:[90,140,180])
    #expect(plan.estimate(at:now) == nil)
    plan.receive(.init(1,"test","recall_notes",""))
    #expect(plan.estimate(at:now) == nil)
    plan.receive(.init(2,"test","search_library",""))
    #expect(plan.activity == "Searching your library")
    #expect(plan.estimate(at:now.addingTimeInterval(1)) == "Est. 1–3 min left")
    var usage = DescriptionUsage(director:director,tracks:125,tokens:nil)
    usage.includeClips(seconds:4)
    plan.receive(.init(2,RadioIdentity.title,"Usage","",usage:usage))
    plan.receive(.init(3,RadioIdentity.title,"Usage","",usage:.init(director:director,tracks:125,tokens:nil)))
    #expect(plan.detail == "125 tracks found  ·  4s of audio sent  ·  2 model replies")
    plan.receive(.init(4,"test","rehearse_passage",""))
    #expect(plan.activity == "Rehearsing the mix")
    plan.receive(.init(5,"test","Reply",""))
    #expect(plan.estimate(at:now) == nil)
  }

  @Test func noFalseCountdownOnColdStartsOrStalls() {
    let t = Date()
    var plan = OpeningPlan(started:t,profile:.init(director),previous:[60,120])
    plan.receive(.init(1,"test","inspect_region",""))
    plan.lastResponse = t
    #expect(plan.estimate(at:t) == nil)
    #expect(plan.estimate(at:t.addingTimeInterval(50)) == "No new reply for 50s")
    plan.previous.append(160)
    plan.lastResponse = t.addingTimeInterval(135)
    #expect(plan.estimate(at:t.addingTimeInterval(140)) == "Est. under 30s left")
    plan.lastResponse = t.addingTimeInterval(300)
    #expect(plan.estimate(at:t.addingTimeInterval(305)) == "Longer than usual")
    #expect(plan.clock(at:t.addingTimeInterval(305)) == "5:05")
    plan.preparing = true
    #expect(plan.estimate(at:t.addingTimeInterval(305)) == "Loading audio")
  }

  @Test func historyRequiresAdjacentResponsesWithMatchingModelAndEffort() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:folder) }
    let db = try MusicMemory(folder.appendingPathComponent("usage.sqlite"))
    let t = Date()
    func record(_ before:Double, effort:DescriptionEffort = .automatic) throws {
      var dj = director
      dj.descriptionEffort = effort
      var usage = DescriptionUsage(director:dj,tracks:12,tokens:nil)
      usage.responseSeconds = 10
      let data = try JSONEncoder().encode(usage)
      var row = try #require(JSONSerialization.jsonObject(with:data) as? Object)
      row["date"] = t.timeIntervalSinceReferenceDate - before
      try db.recordUsage(JSONDecoder().decode(DescriptionUsage.self,from:JSONSerialization.data(withJSONObject:row)))
    }
    try record(300)
    try record(122)
    try record(110,effort:.high)
    try record(72)
    try record(13)
    try record(1)
    let starts = [t,t.addingTimeInterval(-109),t.addingTimeInterval(-60)]
    let result = try db.openingTimes(starts,profile:.init(director))
    #expect(result.count == 1)
    #expect(abs(try #require(result.first) - 23) < 0.01)
  }

  @MainActor @Test func isolatesCancelledRequestsRefillsAndSuccessfulStarts() async throws {
    let domain = "dj-start-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:domain))
    defer { defaults.removePersistentDomain(forName:domain) }
    let log = DJWorkLog(defaults)
    let profile = OpeningPlan.Profile(director)
    func begin(_ kind: DJWork.Kind) -> DirectorMessage.Sink {
      let sink = log.begin(kind,purpose:"Fixture") { _ in }
      log.startOpening(profile,memory:nil,starts:[])
      return sink
    }
    _ = begin(.refill)
    #expect(log.opening == nil)
    let stale = begin(.listener)
    log.finish(outcome:"Stopped")
    #expect(log.opening == nil)
    let sink = begin(.listener)
    stale(.init(1,"test","listen",""))
    #expect(log.opening?.selecting == false)
    sink(.init(1,"test","choose_tracks",""))
    #expect(log.opening?.selecting == true)
    log.preparingAudio()
    #expect(log.opening?.preparing == true)
    try await Task.sleep(for:.milliseconds(1050))
    let song = Song(id:"1",title:"Test",url:URL(fileURLWithPath:#filePath))
    log.finish(Selection(ids:["1"],reason:"",notes:"",sources:[]),queued:[song])
    #expect(log.opening == nil)
    let restored = DJWorkLog(defaults)
    _ = restored.begin(.listener,purpose:"Test") { _ in }
    restored.startOpening(profile,memory:nil,starts:[])
    #expect(restored.opening?.previous.count == 1)
    restored.clear()
    #expect(restored.opening == nil)
    _ = begin(.listener)
    #expect(log.opening?.previous.isEmpty == true)
  }

  @MainActor @Test func statusFitsBothWindowSizes() {
    _ = NSApplication.shared
    let now = Date()
    var plan = OpeningPlan(started:now.addingTimeInterval(-137),profile:.init(director),previous:[120,180,390])
    plan.receive(.init(1,"test","inspect_region",""))
    plan.replies = 21
    plan.candidates = 125
    plan.secondsSent = 30
    let host = NSHostingController(rootView:PlanningRow(plan:plan,now:now,show:{}))
    let compact = host.sizeThatFits(in:NSSize(width:390,height:150))
    let wide = host.sizeThatFits(in:NSSize(width:760,height:150))
    #expect(compact.width <= 390 && wide.width <= 760)
    #expect(compact.height >= 45 && compact.height <= 70)
    #expect(compact.height == wide.height)
  }
}
