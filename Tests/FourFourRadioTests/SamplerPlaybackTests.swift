import AVFoundation
import Testing
@testable import FourFourRadio

extension SamplerTests {
  @Test @MainActor func directorCutsPreviewsAndRehearsesASampleFromHistory() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library()
    let bank = RadioSampleBank()
    var engine = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var turn = 0, key = "", draft = "", preview = ""
    var scheduled: PassagePlayer?
    let dj = DJTurn(messages:[],playing:true,deckControl:{ command in
      if case .arm(let run) = command { scheduled = run; return "Scheduled sample" }
      return "Validated"
    },sampleBank:bank)
    engine.transport = { request in
      turn += 1
      let data = try #require(request.httpBody)
      let body = try #require(try JSONSerialization.jsonObject(with:data) as? Object)
      let inputs = try #require(body["input"] as? [Object])
      let audio = inputs.flatMap { $0["content"] as? [Object] ?? [] }.compactMap { $0["audio_url"] as? String }
      func result() throws -> Object {
        let raw = try #require(inputs.compactMap { $0["output"] as? String }.last)
        return try #require(try JSONSerialization.jsonObject(with:Data(raw.utf8)) as? Object)
      }
      #expect(!String(decoding:data,as:UTF8.self).contains(fx.root.lastPathComponent))
      var args: Object = [:]
      let name: String
      switch turn {
      case 1:
        let brief = try AstraPayload.developer(body)
        let schemas = try Director.json(body["tools"]!)
        #expect(brief.contains("sample_bank") && schemas.contains("repeat_beats") && schemas.contains("hear_key"))
        for control in ["shape_delay","feedback_filter","depth_db","groove_key","master_beat","save_as","until_cycle","slice_beats"] {
          #expect(schemas.contains(control))
        }
        #expect(brief.contains("Channel 5") && brief.contains("duck") && schemas.contains("feedback_filter"))
        #expect(schemas.contains("sampler") && schemas.contains("velocity") && schemas.contains("reverse"))
        name = "sample_bank"
        args = capture
      case 2:
        key = try #require(try result()["key"] as? String)
        #expect(audio.isEmpty)
        name = "sample_bank"
        args["hear_key"] = key
      case 3:
        preview = try #require(audio.first)
        #expect(try result()["seconds_left"] as? Int == 1)
        name = "compose_passage"
        args = ["parts":[root,layer(key)]]
      case 4:
        #expect(audio.isEmpty)
        draft = try #require(try result()["passage"] as? String)
        name = "rehearse_passage"
        args = ["passage":draft,"beat":1,"seconds":1]
      case 5:
        #expect(audio.count == 1 && audio.first != preview)
        #expect(try result()["seconds_left"] as? Int == 0)
        name = "schedule_passage"
        args["passage"] = draft
      case 6:
        #expect(audio.isEmpty && scheduled?.score.clips.last?.sample?.cut.key == key)
        name = "reply"
        args["message"] = "Ready"
      default: throw PlayerIssue("Unexpected tool call")
      }
      let call: Object = ["type":"function_call","name":name,"arguments":try Director.json(args),"call_id":"sample-\(turn)"]
      let response = try JSONSerialization.data(withJSONObject:["output":[call]])
      return (response,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let pick = try await engine.select(catalog:Catalog(Array(songs.values)),instructions:[],notes:"",history:["b"],
      current:songs["a"],excluded:["a","b"],queued:[],clipSeconds:2,mixPoints:true,dj:dj)
    #expect(pick.replyOnly && turn == 6 && bank.saved.count == 1)
    #expect(scheduled?.score.order == ["a"] && scheduled?.score.clips[1].part.deck == 5)
  }

  @Test func sampleControlsAreAvailableWithoutAudioAndOnlyWithMixPoints() throws {
    for provider in [Provider.openAI,.anthropic] {
      let engine = Director(provider:provider,model:"fixture",key:"test",web:false)
      for enabled in [true,false] {
        let tools = engine.tools(allowed:nil,includeWeb:false,hasMemory:false,playbackAudio:false,mixPoints:enabled,
                                 dj:.init(messages:[],playing:true))
        let bank = tools.first { $0["name"] as? String == "sample_bank" }
        #expect((bank != nil) == enabled)
        if let bank {
          let text = try Director.json(bank)
          #expect(text.contains("start_seconds") && !text.contains("hear_key"))
          #expect(text.contains("slice_beats") && text.contains("repeat_beats"))
        }
      }
    }
  }

  @Test @MainActor func sampleProducerMatchesRehearsalAndDoesNotReplaceLead() async throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library(), lib = Catalog(Array(songs.values)), studio = PassageStudio()
    _ = try await studio.samples(capture,library:lib,active:[:],allowance:0,known:{_ in true})
    let cut = try #require(studio.bank.saved.first)
    let plan = try await studio.compose(["parts":[root,layer(cut.key)]],library:lib,active:[:],known:{_ in true})
    let dry = try await studio.compose(["based_on":plan.name,"remove_decks":[5]],library:lib,active:[:],known:{_ in true})
    let reference = try PassagePlayer.excerpt(plan,beat:0,seconds:4)
    let expected = fx.values(reference)
    let plain = fx.values(try PassagePlayer.excerpt(dry,beat:0,seconds:4))
    #expect(plain.prefix(30000).elementsEqual(expected.prefix(30000)))
    #expect(!plain[30000..<48000].elementsEqual(expected[30000..<48000]))
    #expect(plain.suffix(24000).elementsEqual(expected.suffix(24000)))
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var history = [String](), receipts = [String](), pads = [DeckMonitor.Sample]()
    var soloBefore = false, soloAfter = false
    output.onPlayed = { _,s,_ in history.append(s.id) }
    output.onPerformance = { receipts.append($0) }
    output.onChange = { state in
      if let visible = state.head.displayedDecks, let lead = visible.channels.first,
         state.head.decks == nil, lead.peak > 0 {
        if !pads.isEmpty { soloAfter = true } else { soloBefore = true }
      }
      if let deck = state.head.decks?.channels.first(where:{ $0.id == 5 }), let sample = deck.sample {
        if deck.active && sample.playing && deck.peak > 0 {
          #expect(deck.part == "Sample" && deck.effectsLabel == "HP E R")
          pads.append(sample)
        }
      }
    }
    output.setMixPoints(true)
    output.enqueue([songs["a"]!],replace:true,start:false,passages:[try PassagePlayer(plan)])
    try await fx.waitFor { receipts.contains { $0.hasPrefix("Scheduled") } }
    output.setPlaying(true)
    try await fx.waitFor { soloAfter && receipts.contains { $0.hasPrefix("Completed") } }
    #expect(soloBefore && history == ["a"])
    #expect(pads.contains { $0.number == 1 && !$0.reverse && $0.pattern == 0x104 })
    #expect(pads.contains { $0.number == 2 && $0.pitch == -5 && $0.reverse })
    #expect(receipts.contains { $0.contains("Offbeat") })
    for c in 0..<2 {
      let recorded = hardware.blocks.flatMap { Array(UnsafeBufferPointer(start:$0.1.floatChannelData![c],count:Int($0.1.frameLength))) }
      try #require(recorded.count >= 240000)
      let values = UnsafeBufferPointer(start:reference.floatChannelData![c],count:192000)
      let maxError = zip(recorded[48000..<240000],values).map { abs($0-$1) }.max()!
      #expect(maxError < 0.00001)
    }
  }

  @Test func soloKeepsItsChannelBetweenOverlapsAndAfterSeek() throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let songs = try fx.library(), bus = MixBus()
    #expect(bus.snapshot.displayedDecks == nil)
    let a = try MixDeck(songs["a"]!), b = try MixDeck(songs["b"]!)
    let block = try #require(AVAudioPCMBuffer(pcmFormat:AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!,frameCapacity:4800))
    bus.current = a
    let first = try #require(bus.snapshot.displayedDecks)
    #expect(first.count == 1 && first.lead == 1)
    bus.queued = b
    bus.scheduledPoints = .init(exit:0.5,overlap:.init(delay:0,entry:1,rate:1,seconds:1,matched:true,beats:2))
    for _ in 0..<10 { try bus.render(into:block) }
    #expect(bus.renderedDecks?.nextLead?.deck == 2)
    for _ in 0..<9 { try bus.render(into:block) }
    let solo = try #require(bus.snapshot.displayedDecks)
    #expect(solo.lead == 2 && bus.renderedLeadPeak > 0 && solo.channels[0].title == "b")
    _ = try bus.seek(to:6,on:b,rate:1)
    #expect(bus.snapshot.displayedDecks?.lead == 2 && bus.snapshot.displayedDecks?.channels[0].seconds == 6)
    bus.queued = try MixDeck(songs["c"]!)
    bus.scheduledPoints = .init(exit:6.1,overlap:.init(delay:0,entry:1,rate:1,seconds:1,matched:true,beats:2))
    for _ in 0..<6 { try bus.render(into:block) }
    #expect(bus.renderedDecks?.lead == 2 && bus.renderedDecks?.nextLead?.deck == 1)
  }
}
