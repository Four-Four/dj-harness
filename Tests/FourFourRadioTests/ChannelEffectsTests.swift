import AVFoundation
import Testing
@testable import FourFourRadio

struct ChannelEffectsTests {
  typealias Stereo = SIMD2<Float>
  let fixture = PassageTests()

  @Test func impulseEchoTracksBeatAndClosesWithoutTruncatingFeedback() {
    for beats in [0.25,0.5,0.75,1,1.5,2] {
      let fx = ChannelEffects(echoBeats:beats,feedback:0.5,decay:nil,echo:true,reverb:false,beat:0.5)
      fx.setBeat(60/128.0)
      let d = Int((beats * 48000 * 60 / 128).rounded())
      var early: Float = 0, first: Float = 0, repeatPeak: Float = 0
      for i in 0...2*d+8 {
        let x = fx.sample(i == 0 ? Stereo(1,0) : .zero,sends:i==0 ? Stereo(1,0) : .zero,remaining:48000)
        if i == 0 { #expect(x == Stereo(1,0)) }
        else if i < d { early = max(early,abs(x.x),abs(x.y)) }
        if i == d { first = x.x; #expect(x.y == 0) }
        if i >= 2*d { repeatPeak = max(repeatPeak,x.x) }
      }
      #expect(early == 0 && first > 0.3 && first < 0.5)
      #expect(repeatPeak > 0.08 && repeatPeak < first*0.6)
    }
  }

  @Test func reverbIsStereoHasControllableDecayAndEndsDry() {
    func measure(_ decay: Float) -> (early:Float,late:Float,side:Float) {
      let fx = ChannelEffects(echoBeats:nil,feedback:nil,decay:decay,echo:false,reverb:true,beat:0.5)
      var early: Float = 0, late: Float = 0, side: Float = 0
      for i in 0..<72000 {
        let x = fx.sample(i == 0 ? Stereo(1,1) : .zero,sends:i == 0 ? Stereo(0,1) : .zero,remaining:72000-i)
        if i == 0 { #expect(x == Stereo(1,1)); continue }
        if i < 12000 { early += x.x*x.x }
        if i > 36000 { late += x.x*x.x }
        side += abs(x.x-x.y)
        if i == 71999 { #expect(x == .zero) }
      }
      return (early,late,side)
    }
    let short = measure(0.4), long = measure(3.5)
    #expect(short.early > 0.01 && long.side > 0.1)
    #expect(long.late > 0.00001 && long.late < long.early && long.late > short.late*100)
  }

  @Test func sendsRejectSubBassAndDryHasNoLatency() {
    func response(_ hz: Double) -> Double {
      let fx = ChannelEffects(echoBeats:0.25,feedback:0,decay:nil,echo:true,reverb:false,beat:0.5)
      var energy = 0.0
      for i in 0..<12000 {
        let dry = Stereo(repeating: Float(sin(2*Double.pi*hz*Double(i)/48000)))
        let x = fx.sample(dry,sends:Stereo(1,0),remaining:12000)
        if i < 6000 && x != dry { Issue.record("Early wet signal"); break }
        if i >= 6200 { energy += Double((x.x-dry.x)*(x.x-dry.x)) }
      }
      return sqrt(energy/5800)
    }
    let low = response(45), mid = response(800)
    #expect(mid > 0.4 && low < mid*0.3)
  }

  private var lanes: [Object] {
    [["channel":"outgoing","echo_beats":0.75,"decay_seconds":1.2,
      "moves":[["at":0,"echo":0.6,"filter":0.5],["at":0.45,"echo":0.0,"filter":0]] as [Object]],
     ["channel":"incoming","moves":[["at":0.0,"filter":-0.6,"reverb":0.4],
       ["at":0.8,"filter":0,"reverb":0]] as [Object]]]
  }

  @Test func fxDirectionsRoundTripAndRejectMalformedAutomation() throws {
    let song = Song(id:"a",title:"a",url:fixture.root)
    let raw: [Object] = [["id":"a","fx":lanes]]
    let intent = try #require(try MixIntent.parse(raw,allowed:["a":song])["a"])
    let round = try MixIntent.parse([intent.object(id:"a")],allowed:["a":song])
    #expect(round["a"] == intent && intent.fx.count == 2)
    let bad: [Object] = [["channel":"loop"],["echo_beats":0],["feedback":0.95],["decay_seconds":0],
      ["moves":[["at":0.2,"echo":0.5],["at":0.1,"echo":0.4]]],
      ["moves":[["at":1.1,"reverb":0.3]]],["moves":[["at":0,"echo":true] as Object]],
      ["moves":[["at":0,"filter":-2]]],["moves":[["at":0,"reverb":1.1]]],
      ["moves":[["at":0,"delay":0.55]]],["moves":[]]]
    for edit in bad {
      let modified = lanes[0].merging(edit) { _,v in v }
      #expect(throws:PlayerIssue.self) { try TransitionFX.parse([modified],loop:false) }
    }
    #expect(throws:PlayerIssue.self) { try TransitionFX.parse([lanes[0],lanes[0]],loop:true) }
    for provider in [Provider.openAI, .anthropic] {
      let dj = Director(provider:provider,model:"test",key:"fixture",web:false)
      let schemas = dj.tools(allowed:nil,includeWeb:false,hasMemory:false,mixPoints:true,
        dj:DJTurn(messages:[],playing:true))
      for name in ["reply","choose_tracks","compose_passage"] {
        let tool = try #require(schemas.first { $0["name"] as? String == name })
        let text = try Director.json(tool)
        #expect(text.contains("echo_beats") && text.contains("reverb") && text.contains("filter"))
      }
    }
  }

  @Test func tailKeepsItsMeterButReenteringLoopGetsANewCue() {
    let song = Song(id:"a",title:"Lead",url:fixture.root)
    var layer = DeckMonitor.Channel(id:3,title:"Drums",artist:"",role:.layer,loop:4,
                                    seconds:0,bands:.init(repeating:1),peak:0.2,hasReturns:true)
    var head = Playhead(playID:UUID(),song:song)
    var capture = SetCapture(), batch = SetCapture.Batch(generation:0)
    func present() {
      head.decks = DeckMonitor(channels:[layer],name:"Loop",beat:4,beats:16,remaining:6)
      capture.present(head,frames:512,into:&batch)
    }
    present()
    layer.state = .finished
    #expect(layer.returnOnly && !layer.active && layer.part == "FX tail")
    present()
    layer.state = .playing
    present()
    #expect(batch.cues.filter(\.layer).map(\.frame) == [0,1024])
  }

  @Test func soloEffectEditAndFadeTailSurviveRehearsal() async throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let a = try fixture.tone("a",800)
    let catalog = Catalog([a])
    let studio = PassageStudio()
    let rows: [Object] = [["deck":1,"id":"a","cue_seconds":1,"lead_beat":0,"start":0,"end":6,
      "moves":[["beat":0,"gain":1,"echo":1],["beat":1,"gain":1],["beat":1.02,"gain":0,"echo":0],
               ["beat":4,"gain":0],["beat":5,"gain":1]] as [Object]]]
    let base = try await studio.compose(["parts":rows],library:catalog,active:["a":a],known:{_ in true})
    let edits: [Object] = [["part":1,"echo_beats":1,"feedback":0.2,"decay_seconds":1.2,
                            "move":["beat":1,"reverb":0.2,"filter":0] as Object]]
    let revised = try await studio.compose(["based_on":base.name,"edits":edits],
      library:catalog,active:["a":a],known:{_ in true})
    let part = revised.draft.parts[0]
    #expect(part.moves?[1].gain == 1 && part.moves?[1].reverb == 0.2 && part.echo_beats == 1)
    #expect(base.draft.parts[0].echo_beats == nil && base.draft.parts[0].moves?[1].reverb == nil)
    #expect(throws:PlayerIssue.self) { try revised.draft.edited([["part":1,"feedback":1.0]]) }
    #expect(throws:PlayerIssue.self) { try revised.draft.edited([["part":1,"move":["beat":0,"echo":-1]]]) }
    let rendered = fixture.values(try PassagePlayer.excerpt(revised,beat:0,seconds:3))
    let slice = fixture.values(try PassagePlayer.excerpt(revised,beat:1,seconds:1))
    #expect(slice.elementsEqual(rendered[24000..<72000]))
    #expect(fixture.level(rendered,at:0.65,hz:800) > 0.05)
    #expect(fixture.level(rendered,at:1.65,hz:800) < 0.015)
    #expect(fixture.level(rendered,at:2.75,hz:800) > 0.13)
    let rack = PassageRack(), deck = try MixDeck(a)
    #expect(try rack.arm(PassagePlayer(revised),order:[a],current:deck,busy:false).hasPrefix("Scheduled"))
    let start = try #require(rack.nextStart(PassageStart(deck,at:0,rate:1)))
    #expect(start.id == "a" && abs(start.position-4) < 0.00001)
  }

  @Test @MainActor func fourDeckRenderWithLoopedStemMatchesBothRehearsalChannels() async throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let songs = try fixture.library(), drums = try fixture.tone("drums",2700)
    var parts = fixture.parts
    for i in parts.indices {
      var moves = parts[i].moves ?? [.init(beat:Double(parts[i].start))]
      moves[0].filter = i % 2 == 0 ? -0.3 : 0.2
      moves[0].echo = 0.5
      moves[0].reverb = 0.6
      parts[i].moves = moves
      parts[i].echo_beats = [0.25,0.5,0.75,1.5][i]
    }
    parts[3].stem = "drums"
    let score = try DeckPassage.resolve("multifx",.init(parts:parts),songs:songs) { _ in ["drums":drums.url] }
    let rehearsal = try PassagePlayer.excerpt(score,beat:0,seconds:5)
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var receipts = [String](), shown = false
    output.onPerformance = { receipts.append($0) }
    output.onChange = { state in
      if let rows = state.head.decks?.channels, rows.count == 4,
         rows.allSatisfy({ $0.echo > 0 && $0.reverb > 0 && $0.filter != 0 }) { shown = true }
    }
    output.setMixPoints(true)
    output.enqueue(score.order.map { songs[$0]! },replace:true,start:false,passages:[try PassagePlayer(score)])
    try await fixture.waitFor { receipts.contains { $0.hasPrefix("Scheduled") } }
    output.setPlaying(true)
    try await fixture.waitFor { receipts.contains { $0.hasPrefix("Completed multifx") } }
    #expect(shown)
    for ch in 0..<2 {
      let recorded = hardware.blocks.flatMap { block in
        Array(UnsafeBufferPointer(start:block.1.floatChannelData![ch],count:Int(block.1.frameLength)))
      }
      try #require(recorded.count >= 288000)
      let expected = UnsafeBufferPointer(start:rehearsal.floatChannelData![ch],count:240000)
      let error = zip(recorded[48000..<288000],expected).map { abs($0-$1) }.max()!
      #expect(error < 0.00001)
      #expect(expected.allSatisfy { $0.isFinite && abs($0) <= 1 })
    }
  }

  @Test func selectedMixMatchesIndependentLiveRenderAndDryAfterHandoff() async throws {
    defer { try? FileManager.default.removeItem(at:fixture.root) }
    let a = try fixture.tone("a",800), b = try fixture.tone("b",3200)
    func bus() throws -> MixBus {
      let x = MixBus()
      x.current = try MixDeck(a)
      x.queued = try MixDeck(b)
      return x
    }
    let dry = ScheduledMix(exit:1,overlap:Overlap(delay:0,entry:1,rate:1.025,seconds:4,matched:true,beats:8))
    func audition(_ fields: Object, _ plan: ScheduledMix) async throws -> TransitionAudition.Result {
      let args = fields.merging(["seconds":1,"offset_seconds":1]) { a,_ in a }
      let request = try TransitionAudition.Request(args,remaining:1,source:a,destination:b,enabled:true)
      return try await TransitionAudition.render(request,from:a,to:b,live:nil,enabled:true,scheduled:plan)
    }
    let chosen = try await audition(["fx":lanes],dry)
    let mix = chosen.take.mix
    #expect(mix.overlap.fx.count == 2 && chosen.metadata(id:"v",seconds:1,remaining:0)["fx"] != nil)
    let same = try await audition([:],mix)
    let cleared = try await audition(["fx":[]],mix)
    #expect(same.take.mix.overlap.fx == mix.overlap.fx && cleared.take.mix.overlap.fx.isEmpty)
    #expect(try Director.json(same.part) == Director.json(chosen.part))
    #expect(try Director.json(cleared.part) != Director.json(chosen.part))
    let live = try bus()
    live.scheduledPoints = mix
    let preview = try TransitionAudition.excerpt(bus(),plan:mix,offset:2,seconds:3)
    let reference = try TransitionAudition.excerpt(bus(),plan:dry,offset:2,seconds:3)
    let block = try #require(AVAudioPCMBuffer(pcmFormat:preview.format,frameCapacity:4800))
    var shown = false
    for j in 0..<60 {
      try live.render(into:block)
      if let rows = live.renderedDecks?.channels, rows[0].effectsLabel == "HP E", rows[1].effectsLabel == "LP R" {
        shown = true
      }
      guard j>=30 else { continue }
      for ch in 0..<2 {
        let expected = preview.floatChannelData![ch].advanced(by:(j-30)*4800)
        #expect(memcmp(expected,block.floatChannelData![ch],4800*4)==0)
      }
    }
    #expect(shown && live.current?.song.id=="b")
    let p = fixture.values(preview), d = fixture.values(reference)
    #expect(!p.prefix(48000).elementsEqual(d.prefix(48000)))
    #expect(p.suffix(48000).elementsEqual(d.suffix(48000)))
    #expect(p.allSatisfy { $0.isFinite && abs($0)<1 })
  }
}
