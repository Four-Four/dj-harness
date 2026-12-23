import AVFoundation

extension Diagnostics {
  static func checkSelectionEnd(catalog: Catalog, current: Song, next: Song) async throws {
    var replies = 0
    var director = Director(
      provider: .openAI, model: "fixture", key: "", web: true, access: .account)
    director.accountToken = { "test" }
    director.streamTransport = { request in
      replies += 1
      let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! Object
      let tools = (body["tools"] as! [Object])[0]["tools"] as! [Object]
      let names = tools.compactMap { $0["name"] as? String }
      let closing = names == ["choose_tracks"]
      try require(
        !closing || (names == ["choose_tracks"] && body["tool_choice"] as? String == "required"),
        "reserve a decision on last round")
      let args: Object =
        closing ? ["ids": [next.id], "reason": "Fits", "notebook": ""] : ["query": next.title]
      let item: Object = [
        "type": "function_call", "call_id": "call_\(replies)", "namespace": "radio",
        "name": closing ? "choose_tracks" : "search_library", "arguments": try Director.json(args),
      ]
      return (
        try JSONSerialization.data(withJSONObject: ["output": [item]]),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      )
    }
    let picked = try await director.select(
      catalog: catalog, instructions: ["Play a set"], notes: "", history: [], current: current,
      excluded: [current.id])
    try require(
      replies == 4 && picked.ids == [next.id] && picked.timing == .queued,
      "repeated searches end early with a verified choice")

    replies = 0
    director.streamTransport = { request in
      replies += 1
      let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! Object
      let tools = (body["tools"] as! [Object])[0]["tools"] as! [Object]
      let closing = tools.compactMap { $0["name"] as? String } == ["choose_tracks"]
      try require(
        closing == (replies == 8), "empty searches get a final decision within the round budget")
      let args: Object =
        closing
        ? ["ids": [] as [String], "reason": "No local match", "notebook": ""]
        : ["query": "absent title"]
      let item: Object = [
        "type": "function_call", "call_id": "c\(replies)",
        "name": closing ? "choose_tracks" : "search_library", "arguments": try Director.json(args),
      ]
      return (
        try JSONSerialization.data(withJSONObject: ["output": [item]]),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      )
    }
    let empty = try await director.select(
      catalog: catalog, instructions: ["Play an unavailable track"], notes: "", history: [],
      current: current, excluded: [])
    try require(empty.ids.isEmpty && replies == 8, "valid no-match selection")

    replies = 0
    director.streamTransport = { request in
      replies += 1
      let error = ["error": ["code": "subscription_sharing_usage_limit_exceeded"]]
      return (
        try JSONSerialization.data(withJSONObject: error),
        HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!
      )
    }
    do {
      _ = try await director.select(
        catalog: catalog, instructions: ["Play"], notes: "", history: [], current: current,
        excluded: [])
      throw PlayerIssue("Quota test expected an error")
    } catch let failure as PlanFailure {
      try require(
        failure.code == "subscription_sharing_usage_limit_exceeded" && replies == 1,
        "real plan quota stops immediately")
    }

    var stream = AccountStream()
    let item: Object = [
      "id": "fc_1", "type": "function_call", "call_id": "c_1", "namespace": "radio",
      "name": "choose_tracks", "arguments": "{}",
    ]
    let done: Object = ["type": "response.output_item.done", "output_index": 0, "item": item]
    let close: Object = [
      "type": "response.completed", "response": ["status": "completed", "output": []],
    ]
    try require(
      try stream.terminal("data: " + Director.json(done)) == nil, "wait for stream completion")
    let received = try stream.terminal("data: " + Director.json(close))!
    let response = try JSONSerialization.jsonObject(with: received) as! Object
    try require(
      (response["output"] as? [Object])?.first?["call_id"] as? String == "c_1",
      "retain separately streamed track choice")
  }

  // Missing device IDs fall back to the Mac's speakers. Keep the real queue
  // and mixer here, but consume one rendered block per tick in memory.
  private final class QueueProbe: RadioPlaybackOutput {
    let device: AudioOutputDevice?
    init(_ device: AudioOutputDevice) { self.device = device }
    var timeline = RadioPresentationQueue()
    var frame: Int64 { timeline.nextFrame }
    var needsAudio: Bool { timeline.pending == 0 }
    var failure: Error? { nil }
    var diagnostics: [String] { [] }
    func enqueue(_ pcm: AVAudioPCMBuffer) throws {
      try Diagnostics.require(pcm.frameLength > 0, "render requested deck")
      timeline.append(frames: pcm.frameLength, at: timeline.nextFrame)
    }
    func presented() -> Int { timeline.presented(through: frame) }
    func setVolume(_ value: Float) {}
    func play() {}
    func pause() {}
  }

  static func checkQueuedRequest(_ first: Song, _ next: Song) async throws {
    let device = AudioOutputDevice(id: "queue-probe", audioObjectID: 1, name: "Queue probe",
      outputChannelCount: 2, nominalSampleRate: MixDeck.hz, isSystemDefault: true)
    let output = Output(devices: { [device] }, openOutput: { route, _ in QueueProbe(route.device) })
    let (updates, feed) = AsyncStream<OutputState>.makeStream()
    output.onChange = { feed.yield($0) }
    defer { output.setPlaying(false); feed.finish() }
    output.enqueue([first, next], replace: true)
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        var phase = 0
        for await state in updates {
          if phase == 0 && state.head.song?.id == first.id && state.head.incoming?.id == next.id {
            phase = 1
            output.enqueue([next], replace: true, mixNowFrom: first.id)
          } else if phase == 1 && state.immediateTarget == next.id {
            try require(
              state.upcoming.map(\.id) == [next.id] && !state.preparing,
              "reuse prepared requested deck")
            phase = 2
            output.enqueue([next], replace: true, start: true, mixNowFrom: first.id)
          } else if phase == 2 && state.head.song?.id == next.id,
                    case .active = state.routeStatus {
            try require(
              state.immediateTarget == nil && state.upcoming.isEmpty,
              "paused play-now starts target once")
            return
          }
        }
        throw CancellationError()
      }
      group.addTask {
        try await Task.sleep(for: .seconds(8))
        throw PlayerIssue("Timed out waiting for model-directed queue change.")
      }
      defer { group.cancelAll() }
      try await group.next()
    }
  }

  static func checkImmediateMix(_ first: Song, _ second: Song) throws {
    let bus = MixBus()
    let out = try MixDeck(first)
    let inc = try MixDeck(second)
    bus.current = out
    bus.queued = inc
    try out.seek(2.3)
    try require(out.remaining > 12, "well before normal handover")
    try bus.begin(prompt: true)
    guard let overlap = bus.plan else { throw PlayerIssue("Expected immediate blend.") }
    try require(
      overlap.matched && overlap.delay < 0.5 && overlap.rate != 1,
      "early handover on next beat with tempo matching")
    let pcm = AVAudioPCMBuffer(
      pcmFormat: AVAudioFormat(standardFormatWithSampleRate: MixDeck.hz, channels: 2)!,
      frameCapacity: 4096)!
    var peakLevel: Float = 0
    for _ in 0..<12 {
      try bus.render(into: pcm)
      if let channel = pcm.floatChannelData?[0] {
        for frame in 0..<Int(pcm.frameLength) { peakLevel = max(peakLevel, abs(channel[frame])) }
      }
    }
    try require(peakLevel > 0 && peakLevel.isFinite, "handover produces audible PCM")
    bus.finishSoon()
    for _ in 0..<5 { try bus.render(into: pcm) }
    try require(bus.current === inc && bus.plan == nil, "bounded completion of an in-flight blend")
  }
}
