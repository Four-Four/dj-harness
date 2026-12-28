import AVFoundation
import Testing
@testable import FourFourRadio

extension GrooveboxTests {
  @Test func toolsAreAvailableWithMixingAndNoAudioPermission() throws {
    for provider in [Provider.openAI,.anthropic] {
      let engine = Director(provider:provider,model:"fixture",key:"test",web:false)
      for enabled in [true,false] {
        let tools = engine.tools(allowed:nil,includeWeb:false,hasMemory:false,playbackAudio:false,
                                 mixPoints:enabled,dj:.init(messages:[],playing:true))
        let box = tools.first { $0["name"] as? String == "groovebox" }
        #expect((box != nil) == enabled)
        if let box {
          let text = try Director.json(box)
          #expect(text.contains("pcm16") && text.contains("open_hat") && text.contains("hits"))
          #expect(text.contains("groove") && text.contains("min_velocity") && text.contains("item"))
          #expect(text.contains("slice_set") && text.contains("order") && text.contains("fit"))
          let samples = try #require(tools.first { $0["name"] as? String == "sample_bank" })
          let controls = try Director.json(samples)
          #expect(controls.contains("summary_only") && controls.contains("groove_key"))
          #expect(controls.contains("solo_lanes") && controls.contains("mute_lanes"))
        }
      }
    }
  }

  @Test @MainActor func directorDesignsHearsRevisesAndSchedules() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library(), bank = RadioSampleBank()
    var engine = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var turn = 0, key = "", patch = "", revised = ""
    var scheduled: PassagePlayer?
    let dj = DJTurn(messages:[],playing:true,deckControl:{ command in
      if case .arm(let run) = command { scheduled = run; return "Scheduled instrument" }
      return "Validated"
    },sampleBank:bank)
    engine.transport = { request in
      turn += 1
      let data = try #require(request.httpBody)
      let body = try #require(try JSONSerialization.jsonObject(with:data) as? Object)
      let inputs = try #require(body["input"] as? [Object])
      let audio = inputs.flatMap { $0["content"] as? [Object] ?? [] }.compactMap { $0["audio_url"] as? String }
      #expect(audio.count == (turn == 4 ? 1 : 0))
      func result(_ field: String) throws -> String {
        let raw = try #require(inputs.compactMap { $0["output"] as? String }.last)
        let row = try #require(try JSONSerialization.jsonObject(with:Data(raw.utf8)) as? Object)
        return try #require(row[field] as? String)
      }
      var args: Object = [:]
      let name: String
      switch turn {
      case 1:
        #expect(try AstraPayload.developer(body).contains("groovebox"))
        name = "groovebox"
        args = ["name":"Sub","patch":["voice":"kick","hz":45] as Object]
      case 2:
        patch = try result("key")
        name = "groovebox"
        args = ["name":"First","lanes":[["name":"low","sound":patch,"grid":"X..."]]]
      case 3:
        key = try result("key")
        name = "sample_bank"
        args = ["hear_key":key]
      case 4:
        name = "groovebox"
        args = ["based_on":key,"lanes":[["name":"top","sound":"hat","grid":"..x."]]]
      case 5:
        revised = try result("key")
        #expect(revised != key)
        name = "compose_passage"
        args = ["parts":[root,pad(revised)]]
      case 6:
        name = "schedule_passage"
        args = ["passage":try result("passage")]
      case 7:
        name = "reply"
        args = ["message":"Ready"]
      default: throw PlayerIssue("Unexpected tool call")
      }
      let call: Object = ["type":"function_call","name":name,"arguments":try Director.json(args),"call_id":"pattern-\(turn)"]
      let response = try JSONSerialization.data(withJSONObject:["output":[call]])
      return (response,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let pick = try await engine.select(catalog:Catalog(Array(songs.values)),instructions:[],notes:"",history:[],
      current:songs["a"],excluded:["a"],queued:[],clipSeconds:2,mixPoints:true,dj:dj)
    #expect(pick.replyOnly && turn == 7 && bank.saved.count == 3)
    #expect(scheduled?.score.order == ["a"])
    #expect(scheduled?.score.clips.last?.sample?.cut.key == revised)
    #expect(scheduled?.score.clips.last?.sample?.cut.loop?.lanes.count == 2)
  }

  @Test @MainActor func fourDecksPlusKitMatchTheRehearsalOnBothChannels() async throws {
    try await verifyOutput(.pattern)
  }

  @Test @MainActor func fourDecksPlusSlicesMatchBothPreviewChannelsAndDisplay() async throws {
    try await verifyOutput(.slices)
  }

  @Test @MainActor func borrowedRhythmFollowsLeadAndMatchesBothRehearsalChannels() async throws {
    try await verifyOutput(.groove)
  }

  private enum FifthDeck { case pattern, slices, groove }
  @MainActor private func verifyOutput(_ mode: FifthDeck) async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library(), studio = PassageStudio(), lib = Catalog(Array(songs.values))
    var lanes: [Object] = [["name":"rim","sound":"rim","grid":"X..."],["name":"ticks","sound":"hat","grid":"..x."]]
    if mode == .groove {
      let donor = GrooveTransferTests().fixture(studio)
      lanes = [["name":"answer","sound":"rim","groove":["key":donor.cut.key,"band":"high"]]]
    } else if mode == .slices {
      let edits = SliceLaneTests()
      let set = try await edits.prepare(studio,try #require(songs["c"]))
      lanes.append(edits.lane(set,[1,-3,0,5,5,6,-3,0]))
    }
    let kit = try await instrument(studio,["name":"Machine","lanes":lanes,"bpm":130],lib)
    var rows = [root,pad(kit.cut.key)]
    for (i,id) in ["b","c","d"].enumerated() {
      rows.append(["id":id,"deck":i+2,"start":0,"end":8,"cue_seconds":1])
    }
    let plan = try await studio.compose(["parts":rows],library:lib,active:[:],known:{_ in true})
    if mode == .groove {
      let played = try #require(plan.clips.first(where:{ $0.sample != nil })?.sample)
      let offsets = try #require(played.rhythm?.attacks)
      let expected = [6912,31200,54000,78912]
      try #require(offsets.count == expected.count && played.frames.count == 96000)
      for (frame,target) in zip(offsets,expected) {
        #expect(abs(frame-target) <= 96)
        #expect(played.frames[(frame-256)..<frame].allSatisfy { $0 == .zero })
        #expect(played.frames[frame..<(frame+256)].contains { abs($0.x) > 0.01 })
      }
    }
    let reference = try PassagePlayer.excerpt(plan,beat:0,seconds:4)
    let plain = try await studio.compose(["based_on":plan.name,"remove_decks":[5]],library:lib,active:[:],known:{_ in true})
    let dry = fx.values(try PassagePlayer.excerpt(plain,beat:0,seconds:4))
    #expect(!fx.values(reference).elementsEqual(dry))
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var history = [String](), receipts = [String](), visible = false
    output.onPlayed = { _,s,_ in history.append(s.id) }
    output.onPerformance = { receipts.append($0) }
    output.onChange = { state in
      if let decks = state.head.decks, decks.count == 5,
         let deck = decks.channels.first(where: { $0.id == 5 }), let sample = deck.sample {
        if mode == .groove {
          if deck.part == "Groove", sample.grooveLabel == "answer · high rhythm from Source",
             sample.total == 4, sample.number > 2 { visible = true }
        } else if mode == .slices {
          if deck.part == "Slices", sample.slice == -3 { visible = true }
        } else if deck.part == "Pattern", sample.pattern == 0x5555, sample.total == 8, sample.number > 2 {
          visible = true
        }
      }
    }
    output.setMixPoints(true)
    output.enqueue([songs["a"]!],replace:true,start:false,passages:[try PassagePlayer(plan)])
    try await fx.waitFor { receipts.contains { $0.hasPrefix("Scheduled") } }
    output.setPlaying(true)
    try await fx.waitFor { receipts.contains { $0.hasPrefix("Completed") } }
    #expect(history == ["a"] && visible)
    for c in 0..<2 {
      let recorded = hardware.blocks.flatMap { Array(UnsafeBufferPointer(start:$0.1.floatChannelData![c],count:Int($0.1.frameLength))) }
      try #require(recorded.count >= 240000)
      let expected = UnsafeBufferPointer(start:reference.floatChannelData![c],count:192000)
      let error = zip(recorded[48000..<240000],expected).map { abs($0-$1) }.max()!
      #expect(error < 0.00001)
    }
  }
}

extension GrooveboxTests {
  @Test @MainActor func addKitAtAFutureBeatThenEditItsLevel() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let track = try fx.tone("a",330,bpm:126.75)
    let lib = Catalog([track]), studio = PassageStudio()
    let original = try await studio.compose(["parts":[root]],library:lib,active:[:],known:{_ in true})
    var running = original
    let dj = DJTurn(messages:[],playing:true,deckControl:{ control in
      switch control {
      case .snapshot(let snapshot): snapshot.supply(running); return "ready"
      case .revise(let update):
        running = update.replacement.score
        return "accepted"
      default: Issue.record("Unexpected control"); return "unavailable"
      }
    })
    let kit = try await instrument(studio,["name":"Fill","lanes":[["name":"ch","sound":"hat","grid":"..x."]]])
    let add: Object = ["deck":5,"start":4,"end":8,"sampler":["key":kit.cut.key]]
    let args: Object = ["passage":original.name,"at_beat":4,"add_parts":[add]]
    _ = try await studio.revise(args,dj:dj,library:lib,active:[:],known:{_ in false})
    let first = try #require(running.clips.last?.sample)
    #expect(first.cut.loop?.bpm == original.bpm)
    let expected = [0.5,1.5,2.5,3.5].map { Int(($0*48000*original.beat).rounded()) }
    #expect(first.rhythm?.attacks == expected)
    let edit: Object = ["part":2,"move":["beat":7.5,"gain":0.01]]
    _ = try await studio.revise(["passage":running.name,"at_beat":6,"edits":[edit]],
                                dj:dj,library:lib,active:[:],known:{_ in false})
    #expect(running.order == ["a"] && original.clips.count == 1)
    #expect(running.clips.last?.sample?.frames == first.frames)
    #expect(try PassagePlayer(running).sourceIDs == [["a"],[]])
  }

  @Test func fullKitStaysBoundedAndRepeatsWithoutAccumulatedRounding() async throws {
    let studio = PassageStudio()
    let rows: [Object] = (0..<12).map { i in
      ["name":"lane-\(i)","sound":"rim","grid":"X...","gain":1]
    }
    let kit = try await instrument(studio,["name":"Full","beats":16,"bpm":127.3,"lanes":rows])
    #expect(kit.peak <= 0.88)
    #expect(try RadioSample.checkedPeak(kit.frames) <= 0.88001)
    let beat = 60.0/127.3
    let sequence = try SampleSequence(kit,pattern:.init(key:kit.cut.key,repeat_beats:16),start:3,end:515,beat:beat)
    let expected = (0..<32).map { Int((Double(3+16*$0)*beat*48000).rounded()) }
    #expect(sequence.attacks == expected)
    await #expect(throws:PlayerIssue.self) {
      try await instrument(studio,["based_on":kit.cut.key,"lanes":[["name":"overflow","sound":"hat","grid":"X..."]]])
    }
  }
}
