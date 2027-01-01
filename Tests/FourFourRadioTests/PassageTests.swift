import AVFoundation
import Testing
@testable import FourFourRadio

struct PassageTests {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  typealias Part = PassageDraft.Part
  typealias Move = PassageDraft.Move

  func tone(_ name:String, _ hz:Double, bpm:Double = 120, seconds:Int = 22) throws -> Song {
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    let url = root.appendingPathComponent(name+".caf")
    let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let file = try AVAudioFile(forWriting:url,settings:fmt.settings)
    let block = try #require(AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:48000))
    block.frameLength = 48000
    let ch = try #require(block.floatChannelData)
    for i in 0..<48000 {
      ch[0][i] = Float(0.2*sin(2*Double.pi*hz*Double(i)/48000))
      ch[1][i] = ch[0][i]*0.8
    }
    for _ in 0..<seconds { try file.write(from:block) }
    var data = Data("PMAI".utf8)
    func put(_ value: Int,_ n: Int) {
      for j in (0..<n).reversed() { data.append(UInt8(truncatingIfNeeded:value>>(8*j))) }
    }
    let count = Int(Double(seconds)*bpm/60)
    put(28,4); put(52+count*8,4); put(0,16)
    data.append(contentsOf:"PQTZ".utf8)
    put(24,4); put(24+count*8,4); put(0,8); put(count,4)
    for i in 0..<count {
      put(i%4+1,2); put(Int(bpm*100),2); put(Int((Double(i)*60000/bpm).rounded()),4)
    }
    let grid = root.appendingPathComponent(name+".DAT")
    try data.write(to:grid)
    return Song(id:name,title:name,bpm:bpm,duration:Double(seconds),url:url,analysis:grid)
  }
  func library() throws -> [String:Song] {
    try ["a":tone("a",100),"b":tone("b",700),"c":tone("c",1200),"d":tone("d",4000)]
  }
  var parts: [Part] {
    [Part(deck:1,id:"a",start:0,end:6,cue_seconds:1,lead_beat:0),
     Part(deck:2,id:"b",start:1,end:9,cue_seconds:2,lead_beat:4,
          moves:[Move(beat:1,gain:0.2),Move(beat:4,gain:1)]),
     Part(deck:3,id:"c",start:3,end:10,cue_seconds:3,lead_beat:8),
     Part(deck:4,id:"d",start:0,end:10,cue_seconds:0.5,loop_beats:2,
          moves:[Move(beat:0,gain:0.4),Move(beat:5,gain:0.4),Move(beat:6,gain:0),Move(beat:7,gain:0),Move(beat:8,gain:0.6)])]
  }
  func values(_ buffer: AVAudioPCMBuffer) -> [Float] {
    Array(UnsafeBufferPointer(start:buffer.floatChannelData![0],count:Int(buffer.frameLength)))
  }
  func level(_ data: [Float], at seconds: Double, hz: Double, sampleRate: Int = 48000) -> Double {
    let start = Int(Double(sampleRate)*seconds), count = sampleRate/5
    guard start+count <= data.count else { return -1 }
    var x = 0.0, y = 0.0
    for i in 0..<count {
      let angle = 2*Double.pi*Double(i)*hz/Double(sampleRate)
      x += Double(data[start+i])*cos(angle)
      y += Double(data[start+i])*sin(angle)
    }
    return 2*hypot(x,y)/Double(count)
  }

  @Test func fourVoicesTradeLeadsWithoutInterruptingTheLoop() throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let score = try DeckPassage.resolve("test",.init(parts:parts),songs:library())
    #expect(score.order == ["a","b","c"])
    let x = values(try PassagePlayer.excerpt(score,beat:0,seconds:5))
    #expect(x.count == 240000 && x.allSatisfy { $0.isFinite && abs($0) < 1 })
    for f in [100.0,700,1200,4000] { #expect(level(x,at:2.1,hz:f) > 0.05) }
    #expect(level(x,at:0.1,hz:700) < 0.0001)
    #expect(level(x,at:0.6,hz:700) < level(x,at:1.7,hz:700)*0.4)
    #expect(level(x,at:3.1,hz:4000) < 0.0001)
    #expect(level(x,at:4.6,hz:4000) > 0.075)
    #expect(level(x,at:4.6,hz:100) < 0.0001 && level(x,at:4.6,hz:700) < 0.0001)
    #expect(level(x,at:4.6,hz:1200) > 0.13)
    let late = try PassagePlayer.excerpt(score,beat:6,seconds:2)
    let identical = values(late) == Array(x.suffix(96000))
    #expect(identical)
  }

  @Test func filterAndEqActOnOneDeckAndStemReadsTheSelectedSource() throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let songs = try library()
    var events = [Part(deck:1,id:"a",start:0,end:8,cue_seconds:1,lead_beat:0),
                  Part(deck:2,id:"a",start:0,end:8,cue_seconds:2,stem:"vocals",
                      moves:[Move(beat:0,gain:1,low:0,mid:0,high:0),Move(beat:2,low:1,mid:1,high:1),
                             Move(beat:4,filter:0),Move(beat:5,filter:-1)])]
    #expect(throws:PlayerIssue.self) { try DeckPassage.resolve("x",.init(parts:events),songs:songs,stems:{ _ in [:] }) }
    let score = try DeckPassage.resolve("x",.init(parts:events),songs:songs,stems:{ _ in ["vocals":songs["d"]!.url] })
    let mixed = values(try PassagePlayer.excerpt(score,beat:0,seconds:4))
    #expect(level(mixed,at:0.01,hz:4000) < 0.02)
    #expect(level(mixed,at:1.2,hz:4000) > 0.13)
    #expect(level(mixed,at:3,hz:4000) < 0.008)
    #expect(level(mixed,at:3,hz:100) > 0.135)
    events[1].moves = [Move(beat:0,low:0)]
    let eq = try DeckPassage.resolve("eq",.init(parts:events),songs:songs,stems:{ _ in ["vocals":songs["a"]!.url] })
    let cut = values(try PassagePlayer.excerpt(eq,beat:0,seconds:1))
    #expect(level(cut,at:0.2,hz:100) < 0.154)
  }

  @Test func pitchIsPreservedAndInvalidCuesFailBeforePlayback() throws {
    defer { try? FileManager.default.removeItem(at:root) }
    var songs = try library()
    songs["near"] = try tone("near",700,bpm:124)
    var rows = parts
    rows[1].id = "near"
    let plan = try DeckPassage.resolve("test",.init(parts:rows),songs:songs)
    #expect(abs(plan.clips[1].rate-120.0/124) < 0.001)
    let audio = values(try PassagePlayer.excerpt(plan,beat:4,seconds:2))
    #expect(level(audio,at:0.3,hz:700) > 0.1)
    #expect(level(audio,at:0.3,hz:675) < 0.02)
    rows[1].id = "far"
    songs["far"] = try tone("far",700,bpm:156)
    #expect(throws:PlayerIssue.self) { try DeckPassage.resolve("bad",.init(parts:rows),songs:songs) }
    rows[1].cue_seconds = 10000
    #expect(throws:PlayerIssue.self) { try DeckPassage.resolve("bad",.init(parts:rows),songs:songs) }
  }

  @Test func malformedScoresAndStaleChangesCannotDisplaceTheMusic() throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let changes: [(inout [Part]) -> Void] = [
      { $0[1].deck = 1 }, { $0[1].deck = 5 }, { $0[2].lead_beat = 10 }, { $0[3].loop_beats = 20 },
      { $0[2].stem = "vocals" }, { $0[3].start = -1 }, { $0[0].loop_beats = 1 },
      { $0[3].moves = [Move(beat:4,gain:2)] }, { $0[3].moves = [Move(beat:7),Move(beat:2)] },
      { $0[0].cue_seconds = .infinity }
    ]
    for mutation in changes {
      var draft = parts
      mutation(&draft)
      #expect(throws:PlayerIssue.self) { try PassageDraft(parts:draft).validate() }
    }
    var songs = try library()
    let plan = try DeckPassage.resolve("v1",.init(parts:parts),songs:songs)
    let rack = PassageRack(), run = try PassagePlayer(plan), deck = try MixDeck(songs["a"]!)
    let order = plan.order.map { songs[$0]! }
    #expect(rack.arm(run,order:order,current:deck,busy:false).hasPrefix("Scheduled"))
    #expect(rack.arm(run,order:order,current:deck,busy:true).hasPrefix("Rejected"))
    #expect(rack.waiting.count == 1)
    rack.reconcile(Array(order.reversed()),current:deck,busy:false)
    #expect(rack.waiting.isEmpty)
    try deck.seek(1.75)
    #expect(rack.arm(run,order:order,current:deck,busy:false).contains("passed"))
    songs["a"]?.mixIntent.protected = [1.1..<1.5]
    #expect(throws:PlayerIssue.self) { try plan.checkDirections(songs) }
  }

  @MainActor func waitFor(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(14)
    while !condition() {
      if .now > deadline { throw PlayerIssue("Timed out during passage playback.") }
      try await Task.sleep(for:.milliseconds(15))
    }
  }

  // A paused arrangement has no clock. An opening must work on the first
  // request, even when the old lead was halfway through a blend.
  @Test(arguments: ["layers", "blend", "queue", "missing", "early"])
  @MainActor func newProgrammeFromPause(_ mode: String) async throws {
    let suite = "dj-start-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:suite))
    defaults.set(true, forKey:"folderMode")
    // An old disabled preference must not hide arrangement tools after an upgrade.
    defaults.set(false, forKey:"conservativeMixPoints")
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer {
      output.setPlaying(false)
      defaults.removePersistentDomain(forName:suite)
      try? FileManager.default.removeItem(at:root)
    }
    var songs = try library()
    let old = try tone("old",230)
    let next = try tone("old-next",340)
    songs[old.id] = old
    songs[next.id] = next
    if mode == "missing" { songs["a"] = Song(id:"a",title:"Missing",url:root.appendingPathComponent("missing.wav")) }
    let previous = try DeckPassage.resolve("old-mix",.init(parts:[
      Part(deck:1,id:old.id,start:0,end:32,cue_seconds:0,lead_beat:0),
      Part(deck:2,id:next.id,start:0,end:32,cue_seconds:0,loop_beats:4)
    ]),songs:songs)
    let rows = try #require(JSONSerialization.jsonObject(with:JSONEncoder().encode(parts)) as? [Object])
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var calls = 0
    director.transport = { request in
      calls += 1
      let body = try #require(JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let input = try #require(body["input"] as? [Object])
      let context = try AstraPayload.station(input)
      #expect(context["is_playing"] as? Bool == false)
      if calls == 1 {
        #expect(context["mix_points_enabled"] as? Bool == true)
        let tools = try #require(body["tools"] as? [Object])
        let names = Set(tools.compactMap { $0["name"] as? String })
        #expect(names.isSuperset(of:["compose_passage","sample_bank","groovebox","schedule_passage"]))
      }
      let name: String
      var args: Object
      if calls == 1 {
        name = "list_tracks"; args = [:]
      } else if calls == 2 && mode == "early" {
        name = "start_opening"; args = ["id":"a"]
      } else if calls == 2 && mode == "layers" {
        name = "compose_passage"; args = ["parts":rows]
      } else {
        guard calls <= 3 else { throw PlayerIssue("Unexpected retry") }
        name = "choose_tracks"
        args = ["ids":["a","b","c"],"queue_action":"replace","reason":"Ready"]
        if mode == "early" {
          let raw = try #require(input.compactMap { $0["output"] as? String }.last)
          let start = try #require(JSONSerialization.jsonObject(with:Data(raw.utf8)) as? Object)
          #expect(start["started"] as? String == "a")
          args["ids"] = ["b","c"]
        }
        if mode == "queue" { args["timing"] = "queued" }
        if mode == "blend" || mode == "missing" { args["timing"] = "now" }
        if mode == "layers" {
          let raw = try #require(input.compactMap { $0["output"] as? String }.last)
          let result = try #require(JSONSerialization.jsonObject(with:Data(raw.utf8)) as? Object)
          args["use_passages"] = [try #require(result["passage"] as? String)]
        }
      }
      let call:Object = ["type":"function_call","name":name,"arguments":try Director.json(args),"call_id":"test-\(calls)"]
      let data = try JSONSerialization.data(withJSONObject:["output":[call]])
      return (data,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let station = Station(defaults:defaults,output:output,directorFactory:{ director })
    station.catalog = Catalog(Array(songs.values))
    if mode == "blend" {
      output.enqueue([old,next],replace:true,start:true)
      try await waitFor { station.audio.head.incoming?.id == next.id }
      output.next()
    } else {
      output.enqueue([old],replace:true,start:true,passages:[try PassagePlayer(previous)])
    }
    try await waitFor { station.audio.playing && !station.audio.head.mix.isEmpty && !hardware.blocks.isEmpty }
    station.toggle()
    try await waitFor { !station.audio.playing }
    let before = station.audio.head
    let submitted = hardware.blocks.count
    station.send(mode == "queue" ? "Queue these for later" : "Start the new set")
    try await waitFor { !station.working }
    if mode == "queue" || mode == "missing" {
      if mode == "queue" { try await waitFor { station.audio.upcoming.first?.id == "a" } }
      else { #expect(station.issue != nil) }
      #expect(!station.audio.playing && station.audio.head.playID == before.playID)
      #expect(station.audio.head.position == before.position && hardware.blocks.count == submitted)
      return
    }
    try #require(station.issue == nil)
    try await waitFor { station.audio.playing || station.audio.upcoming.contains { $0.id == "a" } }
    try #require(station.audio.playing)
    try await waitFor { station.audio.head.song?.id == "a" && hardware.blocks.count > submitted }
    if mode == "early" { try await waitFor { station.audio.upcoming.count == 2 } }
    try await waitFor { station.work.history.contains { $0.firstOutputSeconds != nil && $0.planSeconds != nil } }
    #expect(station.audio.upcoming.map(\.id) == ["b","c"])
    #expect(station.audio.head.playID != before.playID)
    if mode == "layers" { try await waitFor { station.audio.head.decks?.count == 4 } }
  }

  @Test @MainActor func producerPlaysExactlyTheRehearsalAndReportsPresentedLeads() async throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let songs = try library()
    var plan = try DeckPassage.resolve("live",.init(parts:parts),songs:songs)
    plan.chatCues = MixChat().cues([["beat":0,"text":"Opening"],["beat":4,"text":"Change"],
                                   ["beat":9,"text":"Exit"]] as [Object], beats:plan.draft.length)
    let rehearsal = values(try PassagePlayer.excerpt(plan,beat:0,seconds:5))
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var receipts = [String](), heard = [String](), state = OutputState()
    var displays = [(String?,DeckMonitor)]()
    var firstStateAfterCompletion: OutputState?
    var comments = [String]()
    output.onMixComment = { comments.append($0.text) }
    output.onChange = { value in
      state = value
      // A presented buffer posts its receipts first. The output queue then
      // removes that buffer, refills, and posts the next display state.
      if firstStateAfterCompletion == nil, receipts.contains(where: { $0.hasPrefix("Completed live") }) {
        firstStateAfterCompletion = value
      }
      if let monitor = value.head.decks { displays.append((value.head.song?.title,monitor)) }
    }
    output.onPerformance = { receipts.append($0) }
    output.onPlayed = { _,song,_ in heard.append(song.id) }
    output.setMixPoints(true)
    output.enqueue(plan.order.map { songs[$0]! },replace:true,start:false,passages:[try PassagePlayer(plan)])
    try await waitFor { state.head.song != nil && receipts.contains(where:{$0.hasPrefix("Scheduled")}) }
    #expect(comments.isEmpty && heard.isEmpty && !receipts.contains(where:{$0.hasPrefix("Started")}))
    output.setPlaying(true)
    try await waitFor { firstStateAfterCompletion != nil }
    let completed = try #require(firstStateAfterCompletion)
    #expect(heard == ["a","b","c"])
    #expect(comments == ["Opening","Change","Exit"])
    #expect(displays.contains { $0.1.count == 4 })
    #expect(displays.allSatisfy { title,view in view.channels.first { $0.role == .lead }?.title == title })
    #expect(completed.head.decks == nil)
    #expect(completed.head.song?.id == "c" && completed.head.position >= 6.49)
    #expect(receipts.contains(where: { $0.contains("D4 d loop") }))
    let recorded = hardware.blocks.flatMap { values($0.1) }
    try #require(recorded.count >= 288000)
    let played = Array(recorded[48000..<288000])
    let error = zip(played,rehearsal).map { abs($0-$1) }.max()!
    #expect(error < 0.00001)
    let result = await output.performance(.status,seek:nil,origin:state.head.playID)
    #expect(result.contains("Completed live") && !result.contains(root.lastPathComponent))
  }
}


extension PassageTests {
  @Test @MainActor func directorCanRehearseReviseAndScheduleBeforeAnswering() async throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let songs = try library()
    let rows = try #require(JSONSerialization.jsonObject(with:JSONEncoder().encode(parts)) as? [Object])
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var i = 0
    var first = "", revised = "", firstAudio = ""
    var scheduled: PassagePlayer?
    let turn = DJTurn(messages:[],playing:true,deckControl:{ request in
      if case .arm(let prepared) = request {
        scheduled = prepared
        return "Scheduled with correct queue"
      }
      return "Live deck A"
    },playbackReceipts:["Completed last passage"])
    director.transport = { request in
      i += 1
      let data = try #require(request.httpBody)
      let body = try #require(JSONSerialization.jsonObject(with:data) as? Object)
      let instructions = try AstraPayload.developer(body)
      #expect(instructions.contains("four independent decks"))
      let input = try #require(body["input"] as? [Object])
      let tools = try #require(body["tools"] as? [Object])
      let names = tools.compactMap { $0["name"] as? String }
      #expect(names.contains("compose_passage") && names.contains("rehearse_passage"))
      #expect(names.contains("schedule_passage") && names.contains("deck_status"))
      let audio = input.flatMap { $0["content"] as? [Object] ?? [] }.compactMap { $0["audio_url"] as? String }
      func key() throws -> String {
        let raw = try #require(input.compactMap { $0["output"] as? String }.last)
        let object = try #require(try JSONSerialization.jsonObject(with:Data(raw.utf8)) as? Object)
        return try #require(object["passage"] as? String)
      }
      var args: Object
      let name: String
      switch i {
      case 1:
        #expect(String(decoding:data,as:UTF8.self).contains("Completed last passage"))
        name = "compose_passage"; args = ["parts":rows,"chat_cues":[["beat":0,"text":"First draft"] as Object]]
      case 2:
        first = try key()
        name = "rehearse_passage"; args = ["passage":first,"beat":4,"seconds":1]
      case 3:
        firstAudio = try #require(audio.first)
        name = "compose_passage"; args = ["based_on":first,"parts":[],"remove_decks":[4]]
      case 4:
        #expect(audio.isEmpty)
        revised = try key()
        name = "rehearse_passage"; args = ["passage":revised,"beat":4,"seconds":1]
      case 5:
        #expect(audio.count == 1 && audio.first != firstAudio)
        let allowed = try AstraPayload.allowed(body)
        #expect(!allowed.contains("rehearse_passage") && allowed.contains("schedule_passage"))
        name = "schedule_passage"; args = ["passage":first,"chat_cues":[["beat":3,"text":"Revised after listening"] as Object]]
      case 6:
        #expect(scheduled?.score.clips.count == 4)
        #expect(scheduled?.score.chatCues.map(\.text) == ["Revised after listening"])
        #expect(String(decoding:data,as:UTF8.self).contains("Scheduled with correct queue"))
        #expect(audio.isEmpty)
        name = "reply"; args = ["message":"Ready"]
      default: throw PlayerIssue("Unexpected reply")
      }
      let call:Object = ["type":"function_call","name":name,"arguments":try Director.json(args),"call_id":"test-\(i)"]
      let raw = try JSONSerialization.data(withJSONObject:["output":[call]])
      return (raw,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let pick = try await director.select(catalog:Catalog(Array(songs.values)),instructions:[],notes:"",history:[],
      current:songs["a"],excluded:["a"],queued:["b","c","d"].map { songs[$0]! },clipSeconds:2,mixPoints:true,dj:turn)
    #expect(i == 6 && pick.replyOnly && first != revised)
    #expect(scheduled?.score.name == first && pick.passages.isEmpty)
  }

  @Test func noAudioBudgetStillAllowsLocalComposition() {
    let dj = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    let turn = DJTurn(messages:[],playing:true)
    let names = dj.tools(allowed:nil,includeWeb:false,hasMemory:false,mixPoints:true,dj:turn).compactMap { $0["name"] as? String }
    #expect(names.contains("compose_passage") && !names.contains("rehearse_passage"))
    let disabled = dj.tools(allowed:nil,includeWeb:false,hasMemory:false,playbackAudio:true,mixPoints:false,dj:turn)
    #expect(!disabled.contains { ($0["name"] as? String)?.contains("passage") == true })
  }
}

extension PassageTests {
  // Optional offline exercise on a local collection. Only the four selected
  // files are opened for audio. The app and all output devices stay idle.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["RADIO_PASSAGE_CHECK"] != nil))
  func localFourDeckRender() throws {
    let ids = (ProcessInfo.processInfo.environment["RADIO_PASSAGE_CHECK"] ?? "").components(separatedBy:",")
    try #require(ids.count == 4)
    let export = ProcessInfo.processInfo.environment["RADIO_LIBRARY_XML"].map { URL(fileURLWithPath: $0) }
    let url = try #require(export ?? LibraryReader.defaultDatabase)
    let base = ProcessInfo.processInfo.environment["RADIO_PASSAGE_BASE"].map { URL(fileURLWithPath:$0) }
    let catalog = try LibraryReader.rekordbox(url,cloud:base)
    print("Read \(catalog.songs.count) playable records")
    let songs = try ids.map { id in try #require(catalog.byID[id]) }
    let decks = try songs.map { try MixDeck($0) }
    let second = Double(ProcessInfo.processInfo.environment["RADIO_SECOND_CUE"] ?? "") ?? 124.0
    let cues: [Double] = [125,second,97,134]
    let points = try decks.enumerated().map { i,d -> Double in
      let b = try #require(d.beats.first { $0.time >= cues[i] && $0.downbeat })
      print("Deck \(i+1) \(d.song.title) · \(b.bpm) BPM · \(b.time)s · \(d.duration)s")
      return b.time
    }
    let parts = [
      Part(deck:1,id:ids[0],start:0,end:112,cue_seconds:points[0],lead_beat:0,
        moves:[Move(beat:0),Move(beat:32,high:0.65),Move(beat:74,gain:0.88),Move(beat:80,low:0),
               Move(beat:96,gain:0.4,filter:0.4),Move(beat:112,gain:0)]),
      Part(deck:2,id:ids[1],start:0,end:176,cue_seconds:points[1],lead_beat:80,
        moves:[Move(beat:0,gain:0,low:0,mid:0.35,filter:0.55),Move(beat:32,gain:0.48),
               Move(beat:56,gain:0.55,filter:0.28),Move(beat:80,gain:0.95,mid:1,filter:0),
               Move(beat:82,low:1),Move(beat:140),Move(beat:144,low:0),Move(beat:176,gain:0)]),
      Part(deck:3,id:ids[2],start:96,end:192,cue_seconds:points[2],lead_beat:144,
        moves:[Move(beat:96,gain:0,low:0),Move(beat:132,gain:0.45),Move(beat:144,gain:0.92),
               Move(beat:146,low:1),Move(beat:176,gain:1)]),
      Part(deck:4,id:ids[3],start:8,end:184,cue_seconds:points[3],loop_beats:8,
        moves:[Move(beat:8,gain:0,low:0,filter:0.32),Move(beat:32,gain:0.24),
               Move(beat:80,gain:0.14),Move(beat:110,gain:0.32),Move(beat:144,gain:0.13),Move(beat:184,gain:0)])]
    let score = try DeckPassage.resolve("local",.init(parts:parts),songs:catalog.byID)
    let run = try PassagePlayer(score)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let block = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4096))
    let path = ProcessInfo.processInfo.environment["RADIO_PASSAGE_WAV"]
    let file = try path.map { name in
      try AVAudioFile(forWriting:URL(fileURLWithPath:name),settings:[
        AVFormatIDKey:kAudioFormatLinearPCM,AVSampleRateKey:48000.0,AVNumberOfChannelsKey:2,
        AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,AVLinearPCMIsBigEndianKey:false])
    }
    var peak:Float = 0, longest = 0.0
    var seconds = 0.0, total = 0, active = 0
    while run.frame < run.total {
      let count = run.active.count
      let time = Date()
      try run.render(block)
      let elapsed = Date().timeIntervalSince(time)
      seconds += elapsed
      longest = max(longest,elapsed)
      let n = Int(block.frameLength)
      if count == 4 { active += n }
      total += n
      for channel in 0...1 {
        let samples = UnsafeBufferPointer(start:block.floatChannelData![channel],count:n)
        try #require(samples.allSatisfy { $0.isFinite })
        for v in samples { peak = max(peak,abs(v)) }
      }
      try file?.write(from:block)
    }
    print("PASSAGE CHECK \(Double(total)/48000)s, \(Double(active)/48000)s with four decks, peak \(peak), voices \(run.peaks), render \(seconds)s, worst block \(longest)s")
    #expect(peak < 1 && peak > 0.1 && active > 0 && run.peaks.allSatisfy { $0 > 0.001 })
    #expect(run.lead.song.id == ids[2])
  }
}

private final class SeparationFixture: @unchecked Sendable {
  private let lock = NSLock()
  private var done = Set<URL>()
  private var requests = [URL]()
  private var active = 0, peak = 0
  var totals: [Int] { lock.withLock { [requests.count,peak,active] } }
  func read(_ url:URL) -> [String:URL] {
    lock.withLock { done.contains(url) ? ["vocals":url,"drums":url,"instruments":url,"bass":url] : [:] }
  }
  func prepare(_ url:URL) async throws -> [String:URL] {
    lock.withLock { active += 1; requests.append(url); peak = max(peak,active) }
    defer { lock.withLock { active -= 1 } }
    try await Task.sleep(for:.milliseconds(120))
    if url.lastPathComponent == "bad" { throw PlayerIssue("Private decoder details") }
    _ = lock.withLock { done.insert(url) }
    return read(url)
  }
}

extension PassageTests {
  @Test @MainActor func separationRunsIndependentlyReusesAndCancelsWork() async throws {
    let fixture = SeparationFixture()
    var activity = [String]()
    let jobs = RadioStems(lookup:{fixture.read($0)},render:{try await fixture.prepare($0)},report:{ activity.append($0) })
    let a = Song(id:"a",title:"A",url:root.appendingPathComponent("a"))
    let b = Song(id:"b",title:"B",url:root.appendingPathComponent("b"))
    let bad = Song(id:"bad",title:"C",url:root.appendingPathComponent("bad"))
    let other = Song(id:"other",title:"D",url:root.appendingPathComponent("d"))
    let absent = await jobs.request(a,checkOnly:true)
    #expect(absent.contains("No stems") && fixture.totals == [0,0,0])
    let initial = await jobs.request(a,checkOnly:false)
    #expect(initial.contains("Queued"))
    _ = await jobs.request(a,checkOnly:false)
    _ = await jobs.request(bad,checkOnly:false)
    _ = await jobs.request(b,checkOnly:false)
    try await waitFor { activity.contains("Stems ready · B") }
    #expect(fixture.totals == [3,1,0])
    let ready = await jobs.request(a,checkOnly:false)
    let failed = await jobs.request(bad,checkOnly:true)
    #expect(ready.contains("Ready") && ready.contains("drums"))
    #expect(failed.contains("Failed") && !failed.contains("Private"))
    #expect(fixture.totals == [3,1,0])
    _ = await jobs.request(other,checkOnly:false)
    try await waitFor { fixture.totals.last == 1 }
    await jobs.cancelAll()
    try await waitFor { fixture.totals.last == 0 }
    #expect(!activity.contains("Stems ready · D"))
  }

  @Test @MainActor func directorCanRequestStemsOnlyForKnownTracksWithoutUploadingAudio() async throws {
    let fixture = SeparationFixture()
    let jobs = RadioStems(lookup:{fixture.read($0)},render:{try await fixture.prepare($0)},report:{_ in})
    let a = Song(id:"a",title:"Alpha",url:root.appendingPathComponent("a"))
    let b = Song(id:"b",title:"Beta",url:root.appendingPathComponent("b"))
    var dj = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    var calls = 0
    dj.transport = { request in
      calls += 1
      let data = try #require(request.httpBody)
      let body = try #require(JSONSerialization.jsonObject(with:data) as? Object)
      let tools = try #require(body["tools"] as? [Object])
      #expect(tools.contains { $0["name"] as? String == "request_stems" })
      let raw = String(decoding:data,as:UTF8.self)
      #expect(!raw.contains("audio_url") && !raw.contains(root.lastPathComponent))
      let args:Object
      switch calls {
      case 1: args = ["id":"b"]
      case 2:
        #expect(raw.contains("known recording ID"))
        args = ["id":"a"]
      case 3:
        #expect(raw.contains("Queued for local separation"))
        args = ["message":"Processing"]
      default: throw PlayerIssue("Unexpected extra request.")
      }
      let call:Object = ["name":calls == 3 ? "reply" : "request_stems","call_id":"\(calls)",
                         "type":"function_call","arguments":try Director.json(args)]
      return (try JSONSerialization.data(withJSONObject:["output":[call]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let answer = try await dj.select(catalog:Catalog([a,b]),instructions:[],notes:"",history:[],current:a,
      excluded:["a"],clipSeconds:0,mixPoints:true,dj:.init(messages:[],playing:true,stems:jobs))
    #expect(answer.replyOnly && calls == 3)
    try await waitFor { !fixture.read(a.url).isEmpty }
    #expect(fixture.totals == [1,1,0] && fixture.read(b.url).isEmpty)
  }

  @Test @MainActor func armAndCancelBeforeCueThenRejectAfterSeek() async throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let songs = try library()
    var plan = try DeckPassage.resolve("revision",.init(parts:parts),songs:songs)
    plan.chatCues = MixChat().cues([["beat":0,"text":"Never play"]] as [Object],beats:plan.draft.length)
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState()
    output.onChange = { state = $0 }
    output.setMixPoints(true)
    output.enqueue(plan.order.map { songs[$0]! },replace:true,start:false)
    try await waitFor { state.head.playID != nil && state.upcoming.count == 2 }
    let id = state.head.playID
    var comments = [String]()
    output.onMixComment = { comments.append($0.text) }
    let run = try PassagePlayer(plan)
    let result = await output.performance(.arm(run),seek:nil,origin:id)
    #expect(result.hasPrefix("Scheduled"))
    let cancel = await output.performance(.cancel("revision"),seek:nil,origin:id)
    #expect(cancel == "Canceled revision")
    let token = UUID()
    output.seek(to:3,trackID:"a",token:token)
    try await waitFor { state.lastSeek == token }
    let stale = await output.performance(.arm(run),seek:nil,origin:id)
    let late = await output.performance(.arm(run),seek:token,origin:id)
    #expect(stale.contains("Rejected") && late.contains("passed"))
    #expect(state.head.song?.id == "a" && state.upcoming.map(\.id) == ["b","c"])
    output.setPlaying(true)
    try await waitFor { state.head.position > 3.2 }
    #expect(comments.isEmpty)
  }
}
