import AVFoundation
import Testing
@testable import FourFourRadio

struct TransitionAuditionTests {
  private func tracks(_ folder: URL) throws -> (Song, Song) {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    func track(_ id: String, frequency: Double) throws -> Song {
      let url = folder.appendingPathComponent("private-\(id).caf")
      let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
      let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
      let file = try AVAudioFile(forWriting: url, settings: format.settings)
      buffer.frameLength = buffer.frameCapacity
      for i in 0..<48000 {
        let t = Double(i) / 48000
        // Give each deck a distinct midrange tone above the bass filters.
        let x = Float(0.5 * sin(t * 2 * .pi * frequency) + 0.1 * sin(t * 2 * .pi * frequency * 10))
        buffer.floatChannelData![0][i] = x
        buffer.floatChannelData![1][i] = x * 0.9
      }
      for _ in 0..<30 { try file.write(from: buffer) }
      return Song(id: id, title: id, bpm: 120, duration: 30, url: url)
    }
    return try (track("a", frequency: 62), track("b", frequency: 87))
  }

  @Test func excerptMatchesContinuousPlaybackAtNonUnityRate() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let (a,b) = try tracks(dir)
    let mix = ScheduledMix(exit: 2, overlap: .init(delay: 0, entry: 1, rate: 1.025,
      seconds: 4, matched: true, bassOut: 0.35, bassIn: 0.82))
    func bus() throws -> MixBus {
      let bus = MixBus()
      bus.current = try MixDeck(a)
      bus.queued = try MixDeck(b)
      return bus
    }
    let live = try bus()
    live.scheduledPoints = mix
    let part = try TransitionAudition.excerpt(bus(), plan: mix, offset: 3, seconds: 2)
    #expect(live.current?.position == 0 && live.plan == nil)
    let block = try #require(AVAudioPCMBuffer(pcmFormat: part.format, frameCapacity: 4800))
    for i in 0..<70 {
      try live.render(into: block)
      if i < 50 { continue }
      for c in 0..<2 {
        let start = part.floatChannelData![c].advanced(by: (i-50)*4800)
        #expect(memcmp(start, block.floatChannelData![c], 4800 * MemoryLayout<Float>.stride) == 0)
      }
    }
    #expect(live.current?.song.id == b.id)
  }

  @Test @MainActor func compareTwoVersionsAndAcceptOneWithinSharedAllowance() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let (a,b) = try tracks(dir)
    let library = Catalog([a,b], memoryURL: dir.appendingPathComponent("memory.sqlite"))
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "test", web: true)
    let log = DirectorLog()
    director.transcript = log.begin(model: director.model)
    var calls = 0
    var firstAudio = ""
    var initialTools: String?
    director.transport = { request in
      calls += 1
      let data = try #require(request.httpBody)
      #expect(!String(decoding: data, as: UTF8.self).contains("private-"))
      let body = try #require(try JSONSerialization.jsonObject(with: data) as? Object)
      let inputs = try #require(body["input"] as? [Object])
      let audio = inputs.flatMap { $0["content"] as? [Object] ?? [] }.compactMap { $0["audio_url"] as? String }
      let tools = try #require(body["tools"] as? [Object])
      let names = tools.compactMap { $0["name"] as? String }
      let instructions = try AstraPayload.developer(body)
      let schema = try Director.json(tools)
      if let initialTools { #expect(initialTools == schema) }
      initialTools = schema
      #expect(schema.contains("clip_reports") && !schema.contains("c2_1") && !schema.contains("c3_1"))
      #expect(instructions.contains("library_coverage") && instructions.contains("web search"))
      func call(_ name: String, _ args: Object) throws -> Object {
        ["type":"function_call","name":name,"arguments":try Director.json(args),"call_id":UUID().uuidString]
      }
      let response: [Object]
      switch calls {
      case 1:
        #expect(names.contains("audition_transition") && audio.isEmpty)
        #expect(!names.contains("find_loop_sources") && !instructions.contains("find_loop_sources"))
        let audition = try #require(tools.first { $0["name"] as? String == "audition_transition" })
        let parameters = try #require(audition["parameters"] as? Object)
        let fields = try #require(parameters["properties"] as? Object)
        #expect(fields["loop"] == nil && fields["remove_loop"] == nil)
        #expect(fields["arrangement"] == nil && fields["mix_intents"] == nil)
        #expect(fields["based_on"] != nil && fields["bass_in"] != nil)
        #expect(body["tool_choice"] == nil)
        response = try [call("audition_transition", ["from":"a","to":"bad","seconds":2]),
          call("audition_transition", ["from":"a","to":"b","focus":"middle","seconds":2])]
      case 2:
        #expect(audio.count == 1)
        firstAudio = try #require(audio.first)
        let pcm = try #require(Data(base64Encoded: String(firstAudio.dropFirst("data:audio/pcm;base64,".count))))
        try #require(pcm.count == 2 * 24_000 * 2)
        // Verify the actual HTTP payload independently of the deck renderer.
        func amplitude(_ frequency: Double) -> Double {
          pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            var x = 0.0, y = 0.0
            for i in samples.indices {
              let phase = 2 * Double.pi * frequency * Double(i) / 24000
              let sample = Double(samples[i]) / 32768
              x += sample * cos(phase)
              y += sample * sin(phase)
            }
            return 2 * hypot(x, y) / Double(samples.count)
          }
        }
        #expect(amplitude(620) > 0.01)
        #expect(amplitude(870) > 0.01)
        #expect(amplitude(1100) < 0.001)
        #expect(try Director.json(inputs).contains("mix-1"))
        #expect(try Director.json(inputs).contains("c2_1"))
        #expect(body["tool_choice"] == nil)
        response = try [call("audition_transition", ["from":"a","to":"b","based_on":"mix-1","focus":"middle","seconds":2,"bass_in":0.55,
          "clip_reports":["c2_1":"Two steady tones overlap."]]),
          call("listen", ["id":"b","start_seconds":1,"seconds":2]),
          call("listen", ["id":"a","start_seconds":1,"seconds":1])]
      case 3:
        #expect(audio.count == 2 && !audio.contains(firstAudio))
        let allowed = try AstraPayload.allowed(body)
        #expect(!allowed.contains("audition_transition") && !allowed.contains("listen"))
        #expect(allowed.contains("reply") && allowed.contains("web_search"))
        #expect(try Director.json(tools).contains("use_auditions"))
        #expect(try Director.json(inputs).contains("mix-2"))
        let marker = try #require(inputs.firstIndex { ($0["content"] as? String)?.contains("Audio history") == true })
        #expect(try Director.json(inputs[marker]).contains("c2_1 · Mixed audition mix-1"))
        #expect(try Director.json(inputs[marker + 1]).contains("Two steady tones overlap."))
        #expect(try !Director.json(tools).contains("c2_1"))
        response = try [call("reply", ["use_auditions":["mix-2"],
          "clip_reports":["c3_1":"Unclear.", "c3_2":"Unavailable.", "c2_1":"Late revision."]])]
      default: throw PlayerIssue("Unexpected extra turn")
      }
      let raw = try JSONSerialization.data(withJSONObject: ["output":response,"usage":["input_tokens":200,"output_tokens":20]] as Object)
      return (raw, HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let pick = try await director.select(catalog:library, instructions:[], notes:"", history:[], current:a,
      excluded:["a"], queued:[b], clipSeconds:5, dj:.init(messages:[],playing:true,canSchedule:true))
    let chosen = try #require(pick.auditions.first)
    #expect(calls == 3 && pick.replyOnly && chosen.mix.overlap.bassIn == 0.55)
    #expect(chosen.fits(a,b,enabled:false) && !chosen.fits(b,a,enabled:false))
    #expect(!chosen.fits(a,b,enabled:true))
    let sent = log.entries.filter { $0.title == "Clip sent" }.map(\.preview)
    try #require(sent.count == 3)
    #expect(sent[0].contains("Two steady tones overlap.") && sent[0].contains("mix-1"))
    #expect(sent[1].contains("Unclear.") && sent[1].contains("mix-2"))
    #expect(sent[2].contains("Unavailable.") && sent[2].contains("Music clip"))
    #expect(!sent.joined().contains("Late revision."))
  }

  @Test func unavailableRoutesCannotRequestAuditions() throws {
    for (provider, access) in [(Provider.openAI,DirectorAccess.account),(.anthropic,.apiKey)] {
      var d = Director(provider: provider, model: "gpt-6.3-astra", key: "test", web: false)
      d.access = access
      let tools = d.tools(allowed:nil,includeWeb:false,hasMemory:true,playbackAudio:true,dj:.init(messages:[],playing:true))
      #expect(try !Director.json(tools).contains("audition_transition"))
    }
  }
}
