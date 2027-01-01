// SPDX-License-Identifier: MIT
import AVFoundation
import Testing
@testable import FourFourRadio

struct StemRevisitTests {
  let fx = PassageTests()
  typealias Part = PassageDraft.Part

  @Test @MainActor func scheduledVisitCarriesReadySetsAndPlayedControlsExactlyOnce() async throws {
    let domain = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:domain))
    defer { defaults.removePersistentDomain(forName:domain) }
    let spending = DJSpending(defaults)
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    spending.configure(.openAI,director.model,.apiKey)
    let track = Song(id:"a",title:"A",url:fx.root)
    var events = StemRevisits()
    let pending = StemWindow(passage:"pending",watch:StemWatch(ids:["a"],since:.now),seconds:83.9)
    events.ready("a",set:.fine)
    let dj = DJTurn(messages:[],playing:true,followUp:.stems,spending:spending,
      deckControl:{ _ in "{}" },stems:RadioStems(render:{ _ in [:] },report:{ _ in }),
      stemUpdates:{ fresh in events.updates([pending],freshOnly:fresh) })
    let bank = dj.sampleBank
    var head = Playhead(song:track,bpm:120)
    var lead = DeckMonitor.Channel(id:1,title:"A",artist:"",role:.lead,stemLevels:.init(),
                                   seconds:0,bands:.one,peak:0.5)
    lead.stemLevels?.gains.w = 0.25
    head.decks = DeckMonitor(channels:[lead],name:"test",beat:0,beats:8,remaining:4)
    bank.recent.append(try RecentMixTests().tone(0.1),head:head)
    director.transport = { request in
      let data = try #require(request.httpBody)
      let body = try #require(try JSONSerialization.jsonObject(with:data) as? Object)
      let input = try #require(body["input"] as? [Object])
      let context = try AstraPayload.station(input)
      #expect(context["purpose"] as? String == DJTurn.FollowUp.stems.purpose)
      let row = try #require((context["stem_updates"] as? [Object])?.first)
      #expect(row["seconds_to_render"] as? Int == 83 && row["passage"] as? String == "pending")
      let ready = try #require((row["ready"] as? [Object])?.first)
      #expect(ready["id"] as? String == "a" && ready["stem_set"] as? String == StemSet.fine.key)
      let played = try #require((context["recent_layers"] as? [Object])?.first)
      #expect((played["stem_moves_s"] as? Object)?["instruments"] as? Double == 0.5)
      let wire = String(decoding:data,as:UTF8.self)
      #expect(!wire.contains("Station update. New stems") && !wire.contains("audio_url"))
      let call: Object = ["type":"function_call","call_id":"visit","name":"reply",
                          "arguments":try Director.json(["activity":"Keep the mix."])]
      return (try JSONSerialization.data(withJSONObject:["output":[call]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let choice = try await director.select(catalog:Catalog([track]),instructions:[],notes:"",history:[],
      current:track,excluded:["a"],playback:head,listenerTurn:false,mixPoints:true,dj:dj)
    #expect(choice.replyOnly && choice.ids.isEmpty)
  }

  @Test func everyNewCompletionCanWakeAndStillShowsInStatus() throws {
    var inbox = StemRevisits()
    func claim(_ windows: [StemWindow]) -> Bool { inbox.claimVisit(windows,now:.now.advanced(by:.seconds(4))) }
    inbox.ready("a",set:.bs)
    let watch = StemWatch(ids:["a","b"],since:.now)
    let pending = StemWindow(passage:"first",watch:watch,seconds:80)
    inbox.ready("unrelated",set:.bs)
    #expect(!claim([pending]))
    #expect(inbox.updates([pending],freshOnly:true).isEmpty)
    inbox.ready("a",set:.fine)
    #expect(!claim([]))
    #expect(!claim([StemWindow(passage:"first",watch:watch,seconds:10)]))
    #expect(!claim([StemWindow(passage:"first",watch:watch,seconds:nil)]))
    let premature = inbox.claimVisit([pending])
    #expect(!premature)
    #expect(claim([pending]))
    #expect(!claim([pending]))
    let update = try #require(inbox.updates([pending],freshOnly:true).first)
    #expect(update["seconds_to_render"] as? Int == 80)
    let sets = try #require(update["ready"] as? [Object])
    #expect(sets.count == 1 && sets.first?["stem_set"] as? String == StemSet.fine.key)
    #expect(inbox.updates([pending],freshOnly:true).isEmpty)
    inbox.ready("b",set:nil)
    #expect(claim([pending]))
    #expect(!claim([pending]))
    #expect(inbox.updates([pending],freshOnly:true).count == 1)
    let status = inbox.updates([pending],freshOnly:false)
    #expect((status.first?["ready"] as? [Object])?.count == 2)
    #expect(inbox.updates([],freshOnly:false).isEmpty)
  }

  @Test func groupNearbyResultsWithoutDelayingAnUrgentMixOrAnActiveTurn() throws {
    var inbox = StemRevisits()
    let watch = StemWatch(ids:["a","b"],since:.now)
    let pending = StemWindow(passage:"first",watch:watch,seconds:60)
    func claim(_ window: StemWindow, after: Int = 0) -> Bool {
      inbox.claimVisit([window],now:.now.advanced(by:.seconds(after)))
    }
    inbox.ready("a",set:.fine)
    inbox.ready("b",set:.fine)
    #expect(!claim(pending))
    #expect(claim(pending,after:4))
    let offered = try #require(inbox.updates([pending],freshOnly:true).first)
    #expect((offered["ready"] as? [Object])?.count == 2)
    inbox.ready("a",set:.bs)
    #expect(inbox.updates([pending],freshOnly:true).count == 1)
    #expect(!claim(pending,after:4))
    inbox.ready("b",set:.bs)
    #expect(claim(StemWindow(passage:"first",watch:watch,seconds:21)))
  }

  @Test func openingChatRevisionAndEmptyWatchPreserveBothArrivals() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library(), catalog = Catalog(Array(songs.values))
    let studio = PassageStudio(jobs:RadioStems(render:{ _ in [:] },report:{ _ in }))
    var events = StemRevisits()
    let parts: [Object] = [
      ["id":"a","deck":1,"start":0,"end":6,"cue_seconds":1,"lead_beat":0],
      ["id":"b","deck":2,"start":2,"end":8,"cue_seconds":1,"lead_beat":4]
    ]
    let draft = try await studio.compose(["parts":parts],library:catalog,active:songs) { _ in true }
    events.ready("a",set:.fine)
    let revised = try await studio.compose(["based_on":draft.name,"revisit_stems":[],
        "chat_cues":[["beat":3,"text":"Here comes the riff."] as Object]],library:catalog,active:songs) { _ in true }
    #expect(revised.draft.parts == draft.draft.parts)
    let first = StemWindow(passage:revised.name,watch:try #require(revised.revisit),seconds:80)
    #expect(first.watch.ids == ["a","b"])
    let firstRows = events.updates([first],freshOnly:true)
    #expect((firstRows.first?["ready"] as? [Object])?.first?["id"] as? String == "a")
    let again = try await studio.compose(["based_on":revised.name,"revisit_stems":["c"]],library:catalog,active:songs) { _ in true }
    let second = StemWindow(passage:again.name,watch:try #require(again.revisit),seconds:55)
    #expect(second.watch.ids == ["a","b","c"])
    #expect(events.updates([second],freshOnly:true).isEmpty)
    events.ready("b",set:.bs)
    let wake = events.claimVisit([second],now:.now.advanced(by:.seconds(4)))
    #expect(wake)
    let nextRows = events.updates([second],freshOnly:true)
    #expect((nextRows.first?["ready"] as? [Object])?.first?["id"] as? String == "b")
    #expect((events.updates([second],freshOnly:false).first?["ready"] as? [Object])?.count == 2)
    let direct = try await studio.compose(["parts":parts,"revisit_stems":[]],library:catalog,active:songs) { _ in true }
    let third = StemWindow(passage:direct.name,watch:try #require(direct.revisit),seconds:40)
    #expect(events.updates([third],freshOnly:true).isEmpty)
    events.ready("a",set:.bs)
    #expect(events.updates([third],freshOnly:true).count == 1)
  }

  @Test @MainActor func queueForecastIncludesEarlierJobsAndCachedChoices() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library(), catalog = Catalog(Array(songs.values))
    let a = try #require(songs["a"]), b = try #require(songs["b"])
    let folder = try StemSet.directory(b.url)
    defer { try? FileManager.default.removeItem(at:folder) }
    for spec in [StemSet.fine,.bs] {
      let dir = folder.appendingPathComponent(spec.key)
      try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
      for lane in spec.model.parts { try FileManager.default.copyItem(at:b.url,to:dir.appendingPathComponent(lane+".wav")) }
      try JSONEncoder().encode(spec).write(to:dir.appendingPathComponent("set.json"))
    }
    let allowance = StemAllowance()
    let (gate,signal) = AsyncStream<Void>.makeStream()
    let worker = RadioStems(lookup:{ _ in [:] },preferred:nil,allowance:allowance,render:{ url in
      for await _ in gate { break }
      return ["drums":url,"bass":url,"vocals":url,"instruments":url]
    },report:{ _ in })
    defer { signal.finish() }
    _ = try await worker.requestBatch([a,b],checkOnly:false,set:nil,original:true)
    let cold = await worker.queueForecast()
    #expect(cold["b"]?.first?["eta_s"] is NSNull)
    allowance.observe("original",duration:220,elapsed:110)
    let studio = PassageStudio(jobs:worker)
    let turn = DJTurn(messages:[],playing:true,stems:worker)
    let parts: [Object] = [
      ["id":"a","deck":1,"start":0,"end":6,"cue_seconds":1,"lead_beat":0],
      ["id":"b","deck":2,"start":2,"end":8,"cue_seconds":1,"lead_beat":4]
    ]
    let result = try await studio.perform("compose_passage",args:["parts":parts],dj:turn,
      library:catalog,active:songs,allowance:0,known:{ _ in true }).0
    let json = try #require(JSONSerialization.jsonObject(with:Data(result.utf8)) as? Object)
    let leads = try #require(json["lead_stems"] as? [Object])
    try #require(leads.count == 2)
    #expect(leads[0]["ready"] as? Bool == false)
    #expect(leads[1]["ready"] as? Bool == true)
    #expect(leads[1]["sets"] as? [String] == [StemSet.bs.key,StemSet.fine.key])
    let jobs = leads.compactMap { ($0["jobs"] as? [Object])?.first }
    #expect(jobs.compactMap { $0["position"] as? Int } == [1,2])
    let eta = jobs.compactMap { $0["eta_s"] as? Int }
    try #require(eta.count == 2)
    #expect(eta[1]-eta[0] == 11)
    #expect(!result.contains(folder.path) && !result.contains(a.url.path))
    let after = await worker.queueForecast()
    #expect(after.count == 2)
    await worker.cancelAll()
  }

  @Test func waitingTimeIncludesSoloGapsPlayingAndTempoRecovery() throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library()
    let order = ["a","b","c"].map { songs[$0]! }
    let rack = PassageRack(), deck = try MixDeck(order[0])
    func plan(_ a:String,_ b:String,_ cue:Double) throws -> PassagePlayer {
      var score = try DeckPassage.resolve(a,.init(parts:[
        Part(deck:1,id:a,start:0,end:6,cue_seconds:cue,lead_beat:0),
        Part(deck:2,id:b,start:2,end:8,cue_seconds:1,lead_beat:4)
      ]),songs:songs)
      score.revisit = StemWatch(ids:[b],since:.now)
      return try PassagePlayer(score)
    }
    let first = try plan("a","b",6), second = try plan("b","c",8)
    let live = PassageStart(deck,at:1,rate:1)
    try rack.armBatch([second],order:order,current:deck,busy:false,live:live)
    #expect(rack.coverage(live).stemWatches.first?.seconds == nil)
    try rack.armBatch([first],order:order,current:deck,busy:false,live:live)
    #expect(rack.coverage(live).stemWatches.compactMap(\.seconds) == [5,13])
    let recovering = PassageStart(deck,at:0,rate:1.04)
    #expect(try #require(rack.coverage(recovering).stemWatches.first?.seconds) < 6)
    _ = rack.start("a")
    try first.render(PerformanceWindow.buffer(frames:24000))
    let remains = rack.coverage(live).stemWatches
    #expect(remains.map(\.passage) == ["b"])
    #expect(remains.first?.seconds == 7.5)
    rack.cancel("b",reason:"test")
    #expect(rack.coverage(live).stemWatches.isEmpty)
  }

  @Test @MainActor func completionDuringPreparationIsDeliveredAndDoesNotReplaceTheScore() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library(), catalog = Catalog(Array(songs.values))
    let track = try #require(songs["a"])
    let domain = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:domain))
    defer { defaults.removePersistentDomain(forName:domain) }
    let (gate,signal) = AsyncStream<Void>.makeStream()
    var arrived = false, events = StemRevisits()
    let worker = RadioStems(lookup:{ _ in [:] },preferred:nil,allowance:StemAllowance(defaults),render:{ url in
      for await _ in gate { break }
      return ["drums":url,"bass":url,"vocals":url,"instruments":url]
    },ready:{ id,set in
      events.ready(id,set:set)
      arrived = true
    },report:{ _ in })
    defer { signal.finish() }
    let studio = PassageStudio(jobs:worker)
    let parts: [Object] = [["id":"a","deck":1,"cue_seconds":2,"start":0,"end":8,"lead_beat":0]]
    _ = await worker.request(track,checkOnly:false)
    let score = try await studio.compose(["parts":parts],library:catalog,active:songs) { _ in true }
    #expect(score.revisit?.ids == ["a"])
    let final = try await studio.compose(["parts":parts,"revisit_stems":[]],library:catalog,active:songs) { _ in true }
    #expect(final.revisit?.ids == ["a"])
    await #expect(throws:PlayerIssue.self) {
      try await studio.compose(["parts":parts,"revisit_stems":["unknown"]],library:catalog,active:songs) { _ in false }
    }
    signal.yield()
    try await fx.waitFor { arrived }
    let rack = PassageRack(), deck = try MixDeck(track)
    let live = PassageStart(deck,at:0,rate:1)
    let original = try PassagePlayer(score)
    try rack.armBatch([original],order:[track],current:deck,busy:false,live:live)
    let windows = rack.coverage(live).stemWatches
    #expect(events.updates(windows,freshOnly:true).count == 1)
    #expect(rack.waiting[track.id] === original)
    #expect(original.frame == 0 && original.score.clips[0].stemFiles == nil)
  }

  @Test @MainActor func rehearseARealStemEditAndRejectItIfRenderingHasStarted() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let song = try fx.tone("a",440), catalog = Catalog([song])
    let studio = PassageStudio()
    let part: Object = ["id":"a","deck":1,"cue_seconds":2,"start":0,"end":8,"lead_beat":0]
    let score = try await studio.compose(["parts":[part],"revisit_stems":["a"]],library:catalog,active:[:]) { _ in true }
    let rack = PassageRack(), deck = try MixDeck(song), original = try PassagePlayer(score)
    try rack.armBatch([original],order:[song],current:deck,busy:false,live:nil)
    studio.pendingIDs.insert(score.name)
    let moves: [Object] = [["stem":"drums","beat":0,"gain":0],["stem":"bass","beat":2,"gain":0.4]]
    let edit: Object = ["based_on":score.name,"edits":[["part":1,"stem_moves":moves] as Object],"revisit_stems":[]]
    await #expect(throws:PlayerIssue.self) {
      try await studio.compose(edit,library:catalog,active:[:]) { _ in true }
    }
    #expect(rack.waiting["a"] === original)
    let folder = try StemSet.directory(song.url), spec = StemSet.fine
    defer { try? FileManager.default.removeItem(at:folder) }
    let dir = folder.appendingPathComponent(spec.key)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    for lane in spec.model.parts {
      try FileManager.default.copyItem(at:song.url,to:dir.appendingPathComponent(lane+".wav"))
    }
    try JSONEncoder().encode(spec).write(to:dir.appendingPathComponent("set.json"))
    let changed = try await studio.compose(edit,library:catalog,active:[:]) { _ in true }
    #expect(changed.replaces == score.name && changed.revisit?.ids == ["a"])
    let rehearsal = try PassagePlayer(changed)
    try rehearsal.render(PerformanceWindow.buffer(frames:4096))
    #expect(rehearsal.monitor(from:0,leader:0).channels.first?.stemLevels?.gains.x == 0)
    #expect(rack.waiting["a"] === original && original.frame == 0)
    let prepared = try PassagePlayer(changed)
    let waiting = PassageRack()
    try waiting.armBatch([try PassagePlayer(score)],order:[song],current:deck,busy:false,live:nil)
    try waiting.armBatch([prepared],order:[song],current:deck,busy:false,live:nil)
    #expect(waiting.waiting["a"] === prepared && prepared.frame == 0)
    #expect(rack.start("a") === original)
    let late = rack.arm(try PassagePlayer(changed),order:[song],current:deck,busy:true)
    #expect(late.hasPrefix("Rejected") && rack.playing === original && rack.waiting.isEmpty)
  }
}
