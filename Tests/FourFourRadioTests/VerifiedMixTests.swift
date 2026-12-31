import AVFoundation
import Testing
@testable import FourFourRadio

struct VerifiedMixTests {
  private func fixture(_ root: URL, name: String, offset: Double = 0, muted: Bool = false,
                       tone: Double = 920, bpm: Double = 120) throws -> Song {
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:24000,channels:2))
    let url = root.appendingPathComponent(name+".caf")
    let file = try AVAudioFile(forWriting:url,settings:format.settings)
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:24000))
    pcm.frameLength = 24000
    let samples = try #require(pcm.floatChannelData)
    let duration = 40
    for s in 0..<duration {
      for i in 0..<24000 {
        let t = Double(s)+Double(i)/24000
        let beat = (t-0.25-offset).truncatingRemainder(dividingBy:60/bpm)
        let v = sin(2*Double.pi*tone*beat) + 0.4*sin(2*Double.pi*83*beat)
        let x = muted || beat < 0 || beat > 0.13 ? 0 : Float(v*0.45*exp(-beat*26))
        samples[0][i] = x
        samples[1][i] = x
      }
      try file.write(from:pcm)
    }
    var data = Data("PMAI".utf8)
    func put(_ value: Int,_ n: Int) {
      for j in (0..<n).reversed() { data.append(UInt8(truncatingIfNeeded:value>>(8*j))) }
    }
    let count = Int(Double(duration)*bpm/60)
    put(28,4); put(52+count*8,4); put(0,16)
    data.append(contentsOf:"PQTZ".utf8)
    put(24,4); put(24+count*8,4); put(0,8); put(count,4)
    for i in 0..<count {
      put(i%4+1,2); put(Int(bpm*100),2); put(Int((250+Double(i)*60000/bpm).rounded()),4)
    }
    let analysis = root.appendingPathComponent(name+".DAT")
    try data.write(to:analysis)
    return Song(id:name,title:name,bpm:bpm,duration:Double(duration),url:url,analysis:analysis)
  }
  private func report(_ offset: Double?) -> CueEvidence {
    let e = BeatEvidence(offsetMS:offset,hits:32,windows:2)
    return CueEvidence(track:e,local:e,referenceMS:0)
  }
  private func plan(entry: Double = 2.25) -> ScheduledMix {
    ScheduledMix(exit:4.25,overlap:.init(delay:0,entry:entry,rate:1,seconds:32,matched:true,beats:64),bars:16)
  }

  @Test func calibrationUsesPCMAndCacheFollowsGridAndFile() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let song = try fixture(folder,name:"early",offset:-0.026)
    let a = TimingSource(try MixDeck(song))
    let meter = try BeatTiming(song.url)
    let first = try meter.calibration(a,in:folder)
    #expect(abs(try #require(first.offsetMS)+26) <= 3)
    #expect(BeatTiming.cached(a,in:folder)?.offsetMS == first.offsetMS)
    let changed = TimingSource(song,beats:a.beats.map { Beat(time:$0.time+0.01,bpm:$0.bpm,downbeat:$0.downbeat) },duration:40)
    #expect(BeatTiming.cached(changed,in:folder) == nil)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow:-10)],ofItemAtPath:song.url.path)
    #expect(BeatTiming.cached(a,in:folder) == nil)
    let quiet = try fixture(folder,name:"quiet",muted:true)
    let missing = try BeatTiming(quiet.url).calibration(TimingSource(try MixDeck(quiet)),in:folder)
    #expect(missing.offsetMS == nil)
  }

  @Test func bothRegionsCorrectTheRightWayAndProtectBounds() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:dir) }
    let a = TimingSource(try MixDeck(fixture(dir,name:"a")))
    let b = TimingSource(try MixDeck(fixture(dir,name:"b",offset:-0.026)))
    for (out,inc,shift) in [(a,b,-0.026),(b,a,0.026)] {
      let mix = try plan().verified(from:out,to:inc,position:0,window:.init(),requested:nil,cache:dir)
      #expect(abs(mix.entry-2.25-shift)<0.002)
      #expect(mix.overlap.beatLock != nil && mix.overlap.arrangement != .blend)
      #expect(mix.timing?.outgoing.local.windows == 3 && mix.timing?.incoming.local.windows == 3)
    }
    var limited = plan(entry:0)
    limited.align(report(0),report(-26),window:.init(latestFinish:36.25),position:0,outEnd:40,inEnd:40)
    #expect(limited.exit == 4.25 && limited.entry == 0 && limited.timing?.appliedMS == 0)
    limited.align(report(0),report(-26),window:.init(),position:0,outEnd:40,inEnd:40)
    #expect(abs(limited.exit-4.276)<1e-6 && limited.entry == 0)
    var unknown = plan()
    unknown.align(report(nil),report(0),window:.init(),position:0,outEnd:40,inEnd:40)
    #expect(unknown.entry == 2.25 && unknown.timing?.predictedMS == nil)
    let changing = BeatEvidence.combine([report(-25).local,report(5).local],need:2)
    #expect(changing.conflicted && changing.offsetMS == nil)
    #expect(CueEvidence(track:report(-25).track,local:changing,referenceMS:0).offsetMS == nil)
  }

  @Test func measuredAttacksLandWithinOneMillisecondAcrossSpeedRange() throws {
    for rate in [0.94,0.982,1.026,1.06] {
      let stretch = TimeStretch()
      let period = 24000.0/rate
      let lock = BeatLock(first:1200/rate,period:period)
      var fired = [Int]()
      var previous: Float = 0
      for i in 0..<178000 {
        let sample = try stretch.sample(at:Double(i)*rate,sourceStep:1,rate:rate,beatLock:lock) { pos in
          let p = (pos-1200).truncatingRemainder(dividingBy:24000)
          let impulse: Float = p >= 0 && p<48 ? 1 : 0
          return SIMD2(impulse,impulse)
        }
        if sample.x >= 0.5 && previous < 0.5 { fired.append(i) }
        previous = sample.x
      }
      let expected = (0...8).map { lock.first+Double($0)*period }.filter { $0<178000 }
      #expect(fired.count == expected.count)
      for (actual,target) in zip(fired,expected) { #expect(abs(Double(actual)-target)<48) }
    }
  }

  @Test func independentEQEnvelopesHaveOneBassOwnerAndDistinctLeadChanges() {
    var p = plan().overlap
    for style in [MixArrangement.weave,.relay,.breakaway] {
      p.arrange(style)
      for n in 0...1024 {
        let g = MixPerformance.gains(p,at:Double(n)/1024)
        #expect(g.out.x*g.incoming.x == 0)
      }
      let start = MixPerformance.gains(p,at:0), end = MixPerformance.gains(p,at:1)
      #expect(start.out == SIMD3<Float>(repeating:1) && start.incoming == .zero)
      #expect(abs(end.out.y)+abs(end.out.z)+abs(end.out.x)<0.00001)
      #expect(end.incoming == SIMD3<Float>(repeating:1))
      let half = MixPerformance.gains(p,at:0.5)
      switch style {
      case .weave: #expect(half.out.y > 0.7 && half.incoming.z > 0.8 && half.incoming.y < 0.3)
      case .relay: #expect(half.out.x == 1 && half.incoming.y > 0.9 && half.out.y < 0.1)
      case .breakaway: #expect(half.out.x == 1 && p.bassIn-p.bassOut == 1.0/16)
      default: break
      }
    }
  }

  @Test(arguments:[false,true]) func auditionAndProducerUseIdenticalTimingAndThirdDeckPCM(swap: Bool) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:dir) }
    let a = try fixture(dir,name:"a")
    let b = try fixture(dir,name:"b",offset:-0.026,tone:1400)
    let c = try fixture(dir,name:"c",tone:3500,bpm:124)
    let base = try plan().verified(from:TimingSource(MixDeck(a)),to:TimingSource(MixDeck(b)),
                                   position:0,window:.init(),requested:.weave,cache:dir)
    var loop: Object = ["id":"c","start_seconds":4.1,"beats":4,"from_bar":1,"until_bar":7,"level":0.35]
    if swap {
      loop["low"] = 0.9
      loop["mid"] = 0.3
      loop["high"] = 0.6
      loop["level"] = 0.85
      loop["bass_swap"] = ["from_bar":2,"until_bar":5]
    }
    var args: Object = ["seconds":4,"offset_seconds":3,"advance_ms":3,"arrangement":"relay","loop":loop]
    if swap {
      args["fx"] = [["channel":"loop","moves":[["at":0.1,"echo":0.4,"filter":0.2,"reverb":0.3]]] as Object]
    }
    let request = try TransitionAudition.Request(args,remaining:4,source:a,destination:b,enabled:true)
    let result = try await TransitionAudition.render(request,from:a,to:b,live:nil,enabled:true,scheduled:base,loopSong:c)
    let mix = result.take.mix
    let layer = try #require(mix.overlap.loop)
    #expect(layer.frames.count == 96000 && layer.speed < 1)
    #expect(abs(mix.entry-base.entry-0.003)<1e-6)
    #expect(mix.overlap.arrangement == .relay && mix.timing?.advanceMS == 3)
    #expect(result.take.fits(a,b,enabled:true))
    let receipt = result.metadata(id:"test",seconds:2,remaining:0)
    #expect(receipt["alignment"] != nil)
    #expect(mix.overlap.fx.first?.channel == (swap ? .loop : nil))
    let info = try #require(receipt["loop"] as? Object)
    #expect(info["low"] as? Float == (swap ? 0.9 : 0))
    #expect(info["mid"] as? Float == (swap ? 0.3 : 0.72))
    #expect(info["high"] as? Float == (swap ? 0.6 : 1))
    #expect((info["bass_swap"] != nil) == swap)
    let attacks = try #require(receipt["rendered_attacks"] as? Object)
    #expect((attacks["beats_checked"] as? Int ?? 0) > 0)
    let observed = try #require(receipt["rendered_alignment"] as? Object)
    let renderedGap = try #require(observed["gap_ms"] as? Double)
    #expect(abs(renderedGap+3) <= 2)
    #expect(layer.sample(phase:0,frame:0) == .zero && layer.sample(phase:0.75,frame:0) == .zero)
    let seam = layer.frames.first! - layer.frames.last!
    #expect(abs(seam.x)<0.1 && abs(seam.y)<0.1)
    func decks() throws -> MixBus {
      let bus = MixBus()
      bus.current = try MixDeck(a)
      bus.queued = try MixDeck(b)
      return bus
    }
    let audition = try TransitionAudition.excerpt(decks(),plan:mix,offset:3,seconds:2)
    var plain = mix
    plain.overlap.loop = nil
    let without = try TransitionAudition.excerpt(decks(),plan:plain,offset:3,seconds:2)
    let bus = try decks()
    try bus.current?.seek(mix.exit)
    bus.scheduledPoints = mix
    let block = try #require(AVAudioPCMBuffer(pcmFormat:audition.format,frameCapacity:4800))
    var difference: Float = 0
    for i in 0..<50 {
      try bus.render(into:block)
      if i == 1 || i == 34 || i == 44 {
        let display = try #require(bus.renderedDecks)
        let loopRow = try #require(display.channels.last)
        #expect(loopRow.title == c.title && loopRow.loop == 4)
        #expect(display.count == (i == 1 ? 2 : 3))
        var head = Playhead(song:a,incoming:b)
        head.attachRenderedDecks(display,loop:layer)
        let presented = head.presentedSources(frames:Int(block.frameLength))
        #expect(presented.ids == (i == 1 ? [a.id,b.id] : [a.id,b.id,c.id]))
        if i != 1 {
          let owns = swap && i == 44
          #expect(loopRow.peak > 0)
          if swap { #expect(loopRow.effectsLabel == "HP E R") }
          #expect(loopRow.bands == (swap ? SIMD3(owns ? 0.9 : 0,0.3,0.6) : SIMD3(0,0.72,1)))
          #expect(loopRow.gain == (swap ? 0.85 : 0.35))
          #expect(display.channels[0].bands.x == (owns ? 0 : 1))
          #expect(display.channels[1].bands.x == 0)
        } else { #expect(loopRow.peak == 0) }
      }
      if i < 30 { continue }
      for ch in 0..<2 {
        let j = (i-30)*4800
        let x = audition.floatChannelData![ch].advanced(by:j)
        #expect(memcmp(x,block.floatChannelData![ch],4800*4) == 0)
        for k in 0..<4800 { difference += abs(x[k]-without.floatChannelData![ch][j+k]) }
      }
    }
    #expect(difference > 1)
    #expect(bus.snapshot.mix == "Relay + loop")
    let deck = try #require(bus.current)
    _ = try bus.seek(to:1,on:deck,rate:1)
    #expect(bus.plan == nil && bus.scheduledPoints == nil)
  }

  @Test func invalidLoopsTimingAndArrangementsAreRejected() throws {
    let a = Song(id:"a",title:"a",duration:40,url:URL(fileURLWithPath:"/a"))
    let b = Song(id:"b",title:"b",duration:40,url:URL(fileURLWithPath:"/b"))
    for args: Object in [["advance_ms":16],["advance_ms":true],["arrangement":"bogus"],
                         ["loop":["id":"b","start_seconds":0,"beats":7,"from_bar":0,"until_bar":4] as Object]] {
      var values = args
      values["seconds"] = 2
      #expect(throws: PlayerIssue.self) {
        try TransitionAudition.Request(values,remaining:2,source:a,destination:b,enabled:true)
      }
    }
    let intent = try MixIntent.parse([["id":"a","arrangement":"weave"]],allowed:["a":a])
    #expect(intent["a"]?.arrangement == .weave)
    #expect(intent["a"]?.object(id:"a")["arrangement"] as? String == "weave")
  }

  @Test func measuredEQReducesIncomingKickAndPreservesPitchWhenLocked() throws {
    let stretch = TimeStretch()
    let rate = 1.047
    let lock = BeatLock(first:1200/rate,period:24000/rate)
    var wave = [Float]()
    for i in 0..<96000 {
      let value = try stretch.sample(at:Double(i)*rate,sourceStep:1,rate:rate,beatLock:lock) { p in
        let s = Float(sin(2*Double.pi*440*p/48000))
        let tick = (p-1200).truncatingRemainder(dividingBy:24000)
        return SIMD2(s,tick >= 0 && tick < 48 ? 1 : 0)
      }
      wave.append(value.x)
    }
    let crossings = zip(wave,wave.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
    #expect(abs(Double(crossings)/2-440) < 2)
    for arrangement in [MixArrangement.weave,.relay,.breakaway] {
      var overlap = plan().overlap
      overlap.arrange(arrangement)
      func measure(_ phase: Double, _ hz: Double) -> SIMD2<Float> {
        var performance = MixPerformance()
        var power = SIMD2<Float>.zero
        for i in 0..<14400 {
          let wave = Float(0.25*sin(2*Double.pi*hz*Double(i)/48000))
          let signal = performance.sample(.init(wave,0),.init(0,wave),plan:overlap,t:phase)
          if i >= 4800 { power += signal*signal }
        }
        return (power / (9600*0.25*0.25/2)).squareRoot()
      }
      let before = measure(0.25,60), after = measure(0.95,60)
      #expect(before.x > 0.9 && before.y < 0.1)
      #expect(after.x < 0.1 && after.y > 0.9)
      let top = measure(0.25,5000)
      #expect(top.y > 0.18)
    }
  }

  @Test @MainActor func directorHearsThirdDeckAndCanChangeTheSameTake() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:dir) }
    let a = try fixture(dir,name:"song-a")
    let b = try fixture(dir,name:"song-b",offset:-0.026,tone:1400)
    let c = try fixture(dir,name:"Percussion Tool",tone:3500,bpm:124)
    let catalog = Catalog([a,b,c])
    #expect(catalog.material[c.id] == .tool)
    let base = try plan().verified(from:TimingSource(MixDeck(a)),to:TimingSource(MixDeck(b)),
                                   position:0,window:.init(),requested:.weave,cache:dir)
    let live = Playhead(song:a,position:0,duration:40,bpm:120,incoming:b,schedule:base)
    var dj = Director(provider:.openAI,model:"gpt-6.3-astra",key:"test",web:false)
    var turn = 0
    var first = ""
    dj.transport = { request in
      turn += 1
      let data = try #require(request.httpBody)
      let body = try #require(try JSONSerialization.jsonObject(with:data) as? Object)
      let inputs = try #require(body["input"] as? [Object])
      let audio = inputs.flatMap { $0["content"] as? [Object] ?? [] }.compactMap { $0["audio_url"] as? String }
      let requestText = try Director.json(inputs)
      #expect(!requestText.contains(dir.lastPathComponent))
      var name = "audition_transition"
      var args: Object = ["from":a.id,"to":b.id,"seconds":4,"offset_seconds":3]
      switch turn {
      case 1:
        #expect(requestText.contains("automatic_advance_ms"))
        let brief = try AstraPayload.developer(body)
        let tools = try #require(body["tools"] as? [Object])
        let offered = try Director.json(tools)
        #expect(offered.contains("alignment.expected_gap_ms") && offered.contains("±12 ms") && offered.contains("at least 8 bars"))
        #expect(brief.contains("find_loop_sources") && offered.contains("remove_loop"))
        let guide = try DJToolHelp.lookup(["tools":["compose_passage","audition_transition"]],tools:tools,audio:true)
        #expect(offered.contains("loop.bass_swap") && guide.contains("moves[].low"))
        #expect(offered.contains("echo_beats") && offered.contains("reverb") && offered.contains("solo effect"))
        #expect(!guide.contains("The player filters its bass"))
        #expect(tools.contains { $0["name"] as? String == "find_loop_sources" })
        let audition = try #require(tools.first { $0["name"] as? String == "audition_transition" })
        let parameters = try #require(audition["parameters"] as? Object)
        let fields = try #require(parameters["properties"] as? Object)
        #expect(fields["remove_loop"] != nil && fields["arrangement"] != nil && fields["fx"] != nil)
        let loop = try #require(fields["loop"] as? Object)
        let controls = try #require(loop["properties"] as? Object)
        #expect((controls["beats"] as? Object)?["enum"] as? [Int] == [4,8])
        #expect((controls["from_bar"] as? Object)?["minimum"] as? Int == 0)
        for key in ["low","mid","high","bass_swap"] { #expect(controls[key] != nil) }
        #expect((controls["until_bar"] as? Object)?["description"] as? String != nil)
        name = "find_loop_sources"
        args = ["target_bpm":120]
      case 2:
        #expect(requestText.contains(c.title))
        args["loop"] = ["id":c.id,"start_seconds":4.1,"beats":4,"from_bar":1,"until_bar":7] as Object
        args["fx"] = [["channel":"loop","echo_beats":0.75,"moves":[["at":0.15,"echo":0.3]]] as Object]
      case 3:
        first = try #require(audio.first)
        #expect(requestText.contains("rendered_alignment") && requestText.contains("gap_ms"))
        args["based_on"] = "mix-1"
        args["advance_ms"] = 3
        args["arrangement"] = "relay"
        args["loop"] = ["bass_swap":["from_bar":2,"until_bar":6],"level":0.85,"high":0.4] as Object
      case 4:
        #expect(audio.count == 1 && audio.first != first)
        let json = try #require(inputs.compactMap { $0["output"] as? String }.last)
        let response = try #require(try JSONSerialization.jsonObject(with:Data(json.utf8)) as? Object)
        let chosen = try #require(response["loop"] as? Object)
        #expect(chosen["low"] as? Double == 1)
        #expect((chosen["bass_swap"] as? [String:Int])?["from_bar"] == 2)
        name = "reply"
        args = ["use_auditions":["mix-2"]]
      default: throw PlayerIssue("Unexpected extra turn")
      }
      let call: Object = ["type":"function_call","name":name,"arguments":try Director.json(args),
                          "call_id":UUID().uuidString]
      let raw = try JSONSerialization.data(withJSONObject:["output":[call]])
      return (raw,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let selection = try await dj.select(catalog:catalog,instructions:[],notes:"",history:[],current:a,
      excluded:[a.id],playback:live,queued:[b],clipSeconds:8,mixPoints:true,placement:base.status,
      dj:.init(messages:[],playing:true,canSchedule:true))
    let chosen = try #require(selection.auditions.first?.mix)
    #expect(turn == 4 && chosen.overlap.loop?.request.id == c.id)
    #expect(chosen.overlap.loop?.request.bands == SIMD3(1,0.72,0.4))
    #expect(chosen.overlap.loop?.request.bassSwap == 2..<6)
    #expect(chosen.overlap.fx.first?.channel == .loop && chosen.overlap.fx.first?.echo_beats == 0.75)
    #expect(chosen.overlap.arrangement == .relay && chosen.timing?.advanceMS == 3)
  }

  @Test func peakProtectionLeavesHeadroomAndStereoBalance() {
    for input: Float in [0.0,0.5,1.2,1.31,1.43,2.1,5.0] {
      var left = input, right = -0.75*input
      MixPerformance.limit(&left,&right)
      if input <= 1.3 { #expect(left == input) }
      #expect(left*0.70 < 1 && abs(right+0.75*left)<0.00001)
    }
  }
}

extension VerifiedMixTests {
  @Test func loopEQIsIndependentAndSwapCanBeRevisedOrRemoved() throws {
    let raw: Object = ["id":"kit","start_seconds":3,"beats":8,"from_bar":1,"until_bar":15]
    let legacy = try LoopRequest(raw)
    #expect(legacy.bands == SIMD3(0,0.72,1) && legacy.level == 0.25 && legacy.bassSwap == nil)
    let eq = try LoopRequest(["low":0.18,"mid":0.4,"high":0,"level":1],revising:legacy)
    #expect(eq.bands == SIMD3(0.18,0.4,0) && eq.level == 1 && eq.bassSwap == nil)
    let swap = try LoopRequest(["low":0.85,"bass_swap":["from_bar":2,"until_bar":12]],revising:eq)
    let moved = try LoopRequest(["bass_swap":["from_bar":3,"until_bar":8]],revising:swap)
    #expect(moved.bassSwap == 3..<8 && moved.bands == SIMD3(0.85,0.4,0))
    let removed = try LoopRequest(["bass_swap":NSNull()],revising:moved)
    #expect(removed.bassSwap == nil && removed.bands == SIMD3(0,0.4,0))
    #expect(removed.beats == 8 && removed.start == 3 && removed.id == "kit")
    for edit: Object in [["low":true],["high":1.01],["mid":-0.1],["low":"0.3"],["low":Double.nan],
                          ["level":1.01],["level":false],["bass_swap":true],
                          ["bass_swap":["from_bar":0,"until_bar":2]],
                          ["bass_swap":["from_bar":2,"until_bar":16]],
                          ["bass_swap":["from_bar":2,"until_bar":2]],
                          ["bass_swap":["from_bar":2.5,"until_bar":3.0]],
                          ["bass_swap":["from_bar":true,"until_bar":2] as Object],
                          ["bass_swap":["from_bar":1,"until_bar":7],"low":0]] {
      #expect(throws:PlayerIssue.self) { try LoopRequest(edit,revising:legacy) }
    }
  }

  @Test func timedBassClearsBeforeItReturnsIncludingOverlapEdges() {
    for bars in [8,16,32,64] {
      for window in [0..<bars, 1..<2, (bars-1)..<bars, 2..<(bars-2)] {
        let swap = LoopBassSwap(window,bars:bars)
        var maxJump: Float = 0
        var main: Float = 1, loop: Float = 0
        var shared = 0, full = 0
        let frames = bars*4*1200
        for i in 0...frames {
          let phase = Double(i)/Double(frames)
          let a = swap.mainLow(at:phase), b = swap.loopLow(at:phase)
          if a*b != 0 { shared += 1 }
          if b == 1 { full += 1 }
          maxJump = max(maxJump,abs(a-main),abs(b-loop))
          main = a
          loop = b
        }
        #expect(shared == 0 && full > 0 && main == 1 && loop == 0)
        #expect(maxJump < 0.011)
        #expect(swap.mainLow(at:Double(window.upperBound)/Double(bars)) == 1)
      }
    }
  }

  @Test func lowOnlyDrumABTestAcrossAChangeOfMainRecord() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:dir) }
    let a = try fixture(dir,name:"out"), b = try fixture(dir,name:"in",tone:1300)
    let c = try fixture(dir,name:"drums",tone:92)
    let base = try plan().verified(from:TimingSource(MixDeck(a)),to:TimingSource(MixDeck(b)),
                                   position:0,window:.init(),requested:.weave,cache:dir)
    var spec: Object = ["id":c.id,"start_seconds":4.1,"beats":4,"from_bar":1,"until_bar":15,
                        "level":1,"mid":0,"high":0,"low":1]
    let independent = try LoopLayer.prepare(LoopRequest(spec),song:c,plan:base)
    spec["bass_swap"] = ["from_bar":4,"until_bar":12]
    let request = try TransitionAudition.Request(["seconds":2,"loop":spec],remaining:2,source:a,destination:b,enabled:true)
    let result = try await TransitionAudition.render(request,from:a,to:b,live:nil,enabled:true,scheduled:base,loopSong:c)
    let p = result.take.mix.overlap
    #expect(abs(result.offset - (p.seconds * 0.25 - 1)) < 0.0001)
    let layer = try #require(p.loop)
    var solo = base.overlap
    solo.loop = independent
    var inEnergy = 0.0, outEnergy = 0.0, compare = 0.0
    for i in 0..<24000 {
      let inside = layer.sample(phase:0.35,frame:i)
      let outside = layer.sample(phase:0.15,frame:i)
      let always = independent.sample(phase:0.15,frame:i)
      inEnergy += Double(inside.x*inside.x)
      outEnergy += Double(outside.x*outside.x)
      compare += Double(abs(inside.x-always.x))
    }
    #expect(inEnergy > 1 && outEnergy == 0 && compare < 0.001)
    for arrangement in MixArrangement.allCases {
      var mix = p
      mix.arrange(arrangement)
      solo.arrange(arrangement)
      for i in 0...1024 {
        let t = Double(i)/1024
        let g = MixPerformance.gains(mix,at:t), original = MixPerformance.gains(solo,at:t)
        if (0.25...0.74).contains(t) {
          if g.out.x != 0 || g.incoming.x != 0 { Issue.record("Main bass present in loop window"); break }
        }
        if t < 0.24 || t >= 0.75 {
          if g.out != original.out || g.incoming != original.incoming { Issue.record("Main envelope changed outside swap"); break }
        }
        if g.out.y != original.out.y || g.out.z != original.out.z ||
           g.incoming.y != original.incoming.y || g.incoming.z != original.incoming.z {
          Issue.record("Bass swap changed mid or high"); break
        }
      }
    }
  }
}
