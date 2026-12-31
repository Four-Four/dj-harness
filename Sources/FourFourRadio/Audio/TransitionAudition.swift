import AVFoundation
import RadioBackend

/// Audition IDs live for one decision. A saved handover can recreate the
/// plan under a new ID after checking both sources and timing directions.
struct TransitionTake: Sendable {
  let from: String
  let to: String
  let analysed: Bool
  let mix: ScheduledMix
  var reference: PlaybackReference?

  func fits(_ source: Song, _ destination: Song, enabled: Bool) -> Bool {
    guard source.id == from, destination.id == to, enabled == analysed else { return false }
    guard enabled else { return true }
    let window = source.mixIntent.window(into: destination.mixIntent)
    let p = mix.overlap
    let arrival = p.style == .automatic ? p.seconds * p.rate : 0
    return mix.exit >= window.earliestExit && mix.exit + p.seconds <= window.latestFinish + 0.00001
      && mix.entry >= window.earliestEntry && mix.entry + arrival <= window.latestArrival + 0.00001
  }
}

enum TransitionAudition {
  static let useSchema: Object = [
    "type": "array", "items": ["type": "string"], "maxItems": 8, "uniqueItems": true,
    "description": "Use these audition IDs from this turn for adjacent pairs in the resulting queue. One version per pair. No need to repeat its settings. Omit to keep the normal plan. Cannot interrupt a mix or move playback backwards."
  ]

  static let toolHelp = """
    preview_transition estimates placement. audition_transition renders the actual mix. Spend listening time where it could change your mind. You might listen for the instant a new rhythm takes over, whether the bass loses weight, or whether one hook crowds the other. Use based_on to revisit a delivered take. The same offset_seconds lets you compare versions at the same point in the overlap.

    alignment estimates timing from the sources. rendered_alignment measures the two main decks after tempo adjustment and before EQ in this clip. A positive gap means the incoming attacks are late. A small advance_ms can move them earlier. Use your ears when judging the groove. A missing measurement means uncertain timing. rendered_attacks flags coincident or closely spaced attacks after processing. They can be other percussion. Listen to the highlighted beats before deciding.

    listen and audition_transition share clip_seconds_available. Only the requested mono passage is heard. An audition changes nothing until you select its ID via use_auditions on reply or choose_tracks in this turn. Keep useful findings with the exact pair and cues.
    """

  struct Request: Sendable {
    let seconds: Int
    let focus: String
    let offset: Double?
    let style: RadioHandover?
    let edits: [String: MixIntent]
    let bassOut: Double?
    let bassIn: Double?
    let arrangement: MixArrangement?
    let advance: Double?
    let fx: [TransitionFX]?
    let removeLoop: Bool
    let loop: LoopRequest?

    init(_ args: Object, remaining: Int, source: Song, destination: Song, enabled: Bool,
         revising prior: LoopRequest? = nil) throws {
      func number(_ key: String, _ range: ClosedRange<Double>) throws -> Double? {
        guard let value = args[key] else { return nil }
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              range.contains(n.doubleValue) else { throw PlayerIssue("Check \(key) and its range.") }
        return n.doubleValue
      }
      guard source.id != destination.id, let n = try number("seconds", 1...12),
            let length = Int(exactly: n), length <= remaining else {
        throw PlayerIssue("Use two different recordings and 1–12 whole seconds within the remaining allowance.")
      }
      seconds = length
      focus = args["focus"] as? String ?? "bass"
      guard ["start", "middle", "bass", "end"].contains(focus) else { throw PlayerIssue("Unknown focus.") }
      offset = try number("offset_seconds", -12...7200)
      style = (args["style"] as? String).flatMap(RadioHandover.init)
      if args["style"] != nil && style == nil { throw PlayerIssue("Use automatic, fade or cut.") }
      edits = try MixIntent.parse(args["mix_intents"], allowed: [source.id: source, destination.id: destination])
      if !enabled && !edits.isEmpty { throw PlayerIssue("Mix points are off. Omit mix_intents.") }
      bassOut = try number("bass_out", 0.2...0.8)
      bassIn = try number("bass_in", 0.5...0.95)
      advance = try number("advance_ms", -15...15)
      arrangement = (args["arrangement"] as? String).flatMap(MixArrangement.init)
      if args["arrangement"] != nil && arrangement == nil { throw PlayerIssue("Unknown arrangement.") }
      fx = try args["fx"].map { try TransitionFX.parse($0,loop:enabled) }
      removeLoop = args["remove_loop"] as? Bool == true
      if let raw = args["loop"] {
        guard !removeLoop else { throw PlayerIssue("Choose a loop or remove it.") }
        guard let fields = raw as? Object else { throw PlayerIssue("Supply one loop description.") }
        guard enabled else { throw PlayerIssue("This preview does not support a loop.") }
        loop = try LoopRequest(fields, revising:prior)
      } else { loop = nil }
    }
  }

  struct Result {
    let take: TransitionTake
    let offset: Double
    let part: Object
    let measured: Object?
    var attacks: Object?
    var comparison: Object?
    var comparisonPCM: AVAudioPCMBuffer? { take.reference?.pcm }

    func metadata(id: String, seconds: Int, remaining: Int) -> Object {
      let p = take.mix.overlap
      var data: Object = ["audition_id": id, "from": take.from, "to": take.to,
        "style": p.style.rawValue, "exit_seconds": take.mix.exit, "entry_seconds": p.entry,
        "matched": p.matched, "incoming_rate": p.rate, "duration_seconds": p.seconds,
        "clip_offset_seconds": offset, "length_seconds": seconds, "seconds_left": remaining]
      data.merge(take.mix.performance) { original,_ in original }
      data["rendered_alignment"] = measured
      data["rendered_attacks"] = attacks
      data["phrase_bars"] = take.mix.bars
      if p.style == .automatic {
        data["bass_out"] = p.bassOut
        data["bass_in"] = p.bassIn
      } else {
        data["incoming_starts_after_seconds"] = p.seconds
      }
      return data
    }
  }

  /// No device, live deck, speech, queue, history or master volume is touched.
  static func render(_ request: Request, from source: Song, to destination: Song,
                     live: Playhead?, enabled: Bool, scheduled: ScheduledMix?, loopSong: Song? = nil, measureOnly: Bool = false) async throws -> Result {
    let job = Task.detached(priority: .utility) {
      try Task.checkCancellation()
      var a = source, b = destination
      if let edit = request.edits[a.id] { a.mixIntent = edit }
      if let edit = request.edits[b.id] { b.mixIntent = edit }
      let reuse = a.mixIntent == source.mixIntent && b.mixIntent == destination.mixIntent
        && (request.style == nil || request.style == scheduled?.overlap.style)
      b.handover = request.style ?? (reuse ? scheduled?.overlap.style : nil) ?? b.handover
      let bus = MixBus()
      bus.mixPointsEnabled = enabled
      let out = try MixDeck(a)
      try Task.checkCancellation()
      let inc = try MixDeck(b)
      bus.current = out
      bus.queued = inc
      let start = live?.position ?? (enabled ? a.mixIntent.enterAfter ?? 0 : 0)
      let window = enabled ? a.mixIntent.window(into: b.mixIntent) : .init()
      guard start < min(out.duration, window.latestFinish), window.earliestEntry < inc.duration else {
        throw PlayerIssue("This cue has passed or lies outside the recording.")
      }
      var plan: ScheduledMix
      if reuse, let scheduled {
        plan = scheduled
      } else if enabled, b.handover == .automatic,
                let first = try await out.preparation.prepared(),
                let next = try await inc.preparation.prepared(),
                let points = try RadioMixPlacement.choose(from: first, position: start,
                  soloStart: live?.soloStart ?? start, to: next, id: b.id, window: window) {
        plan = ScheduledMix(points)
      } else {
        let exit = max(start, bus.fallbackStart(from: out, to: inc))
        guard exit < out.duration else { throw PlayerIssue("No time left for this handover.") }
        try out.seek(exit)
        plan = ScheduledMix(exit: exit, overlap: Overlap.plan(from: out, to: inc, window: window))
      }
      let firstSource = TimingSource(out), nextSource = TimingSource(inc)
      let alreadyScheduled = reuse && scheduled != nil
      if !alreadyScheduled {
        plan = try plan.verified(from:firstSource,to:nextSource,position:start,window:window,
          requested:enabled ? a.mixIntent.arrangement : nil)
      }
      if let arrangement = request.arrangement {
        guard let bars = plan.bars, bars >= 8 else { throw PlayerIssue("Choose a long phrase overlap for an arrangement.") }
        plan.overlap.arrange(arrangement)
      }
      if let requested = request.advance {
        // The DJ adjustment is absolute relative to the automatic correction.
        let change = requested - (plan.timing?.advanceMS ?? 0)
        guard plan.timing?.predictedMS != nil,
              plan.advance(change,window:window,position:start,outEnd:out.duration,inEnd:inc.duration) else {
          throw PlayerIssue("A timing adjustment needs measured attacks and room within the allowed cues.")
        }
        plan.timing?.advanceMS = requested
      }
      if request.removeLoop {
        plan.overlap.loop = nil
        plan.overlap.fx.removeAll { $0.channel == .loop || $0.duck?.source == 3 }
      }
      if let loop = request.loop {
        guard let loopSong, loop.id != a.id, loop.id != b.id else { throw PlayerIssue("Choose a distinct third track.") }
        plan.overlap.loop = try LoopLayer.prepare(loop,song:loopSong,plan:plan)
      }
      if let fx = request.fx { plan.overlap.fx = fx }
      else if !alreadyScheduled && enabled { plan.overlap.fx = a.mixIntent.fx }
      if !plan.overlap.fx.isEmpty {
        guard plan.overlap.style == .automatic, plan.overlap.matched, plan.overlap.beats > 0 else {
          throw PlayerIssue("Effects need a beat-matched overlap. Use fx: [] for a dry version.")
        }
        if plan.overlap.loop == nil && plan.overlap.fx.contains(where: { $0.channel == .loop || $0.duck?.source == 3 }) {
          throw PlayerIssue("The loop FX channel needs a third deck.")
        }
      }
      if let cut = request.bassOut { plan.overlap.bassOut = cut }
      if let restore = request.bassIn { plan.overlap.bassIn = restore }
      let p = plan.overlap
      guard p.bassOut <= p.bassIn else { throw PlayerIssue("Clear outgoing bass before returning incoming bass.") }
      guard p.style == .automatic || (request.bassIn == nil && request.bassOut == nil) else {
        throw PlayerIssue("Bass controls apply to overlapping mixes only.")
      }
      var take = TransitionTake(from: a.id, to: b.id, analysed: enabled, mix: plan)
      guard plan.exit >= start, take.fits(source, destination, enabled: enabled),
            take.fits(a, b, enabled: enabled) else {
        throw PlayerIssue("The blend conflicts with existing timing or a protected passage. Try another cue.")
      }
      let center: Double
      switch request.focus {
      case "start": center = 0
      case "middle": center = p.seconds / 2
      case "end": center = p.seconds
      default:
        if let swap = p.loop?.request.bassSwap, let bars = plan.bars {
          center = p.seconds * Double(swap.lowerBound) / Double(bars)
        } else {
          center = p.style == .automatic ? p.seconds * p.bassIn : p.seconds
        }
      }
      let length = Double(request.seconds)
      let offset = request.offset ?? max(start - plan.exit, center - length / 2)
      guard offset + length > 0, offset < p.seconds, plan.exit + offset >= start - 0.00001 else {
        throw PlayerIssue("Include part of the handover. Offset is relative to mix start, in seconds.")
      }
      if let loop = p.loop, request.loop != nil, max(offset,loop.start*p.seconds) >= min(offset+length,loop.end*p.seconds) {
        throw PlayerIssue("Place the audition inside the third deck’s bar range using offset_seconds.")
      }
      let meter = AuditionMeter(offset:offset,seconds:request.seconds,plan:plan,compare:measureOnly)
      bus.auditionMeter = meter
      let pcm = try excerpt(bus, plan: plan, offset: offset, seconds: request.seconds)
      let measured = try? meter?.report()
      try Task.checkCancellation()
      var comparison: Object?
      if measureOnly {
        var row = ComparisonMeter.output(pcm)
        if let metrics = meter?.comparison {
          try metrics.pair(from:a,to:b,plan:plan)
          row.merge(metrics.report) { _,new in new }
        }
        comparison = row
      }
      if enabled { take.reference = PlaybackReference(from:a,to:b,offset:offset,pcm:pcm) }
      return Result(take:take,offset:offset,part:measureOnly ? [:] : try AudioComparison.encode(pcm,seconds:request.seconds),
                    measured:measured,attacks:meter?.attacks?.report,comparison:comparison)
    }
    return try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
  }

  // Seek only the outgoing solo. Run every frame of the transition up to
  // the excerpt so the stretcher and both bass filters have the live history.
  static func excerpt(_ bus: MixBus, plan: ScheduledMix, offset: Double, seconds: Int) throws -> AVAudioPCMBuffer {
    let hz = MixDeck.hz
    let start = Int((offset * hz).rounded())
    let count = Int(hz) * seconds
    guard let out = bus.current, bus.queued != nil,
          let format = AVAudioFormat(standardFormatWithSampleRate: hz, channels: 2),
          let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
          let clip = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(count)),
          let dest = clip.floatChannelData, let input = block.floatChannelData else {
      throw PlayerIssue("Cannot allocate the mix excerpt.")
    }
    try out.seek(plan.exit + Double(min(0, start)) / hz)
    bus.scheduledPoints = plan
    var cursor = min(0, start)
    while cursor < start + count {
      try Task.checkCancellation()
      try bus.render(into: block)
      let frames = Int(block.frameLength)
      guard frames > 0 else { throw PlayerIssue("The recording ends inside the excerpt. Try a shorter clip.") }
      let lower = max(start, cursor), upper = min(start + count, cursor + frames)
      if upper > lower {
        for channel in 0..<2 {
          dest[channel].advanced(by: lower - start).update(from: input[channel].advanced(by: lower - cursor), count: upper - lower)
        }
      }
      cursor += frames
    }
    clip.frameLength = clip.frameCapacity
    return clip
  }
}

extension Director {
  func auditionTool(mixPoints: Bool) -> Object {
    let id: Object = ["type": "string"]
    var fields: Object =
      ["from": id, "to": id, "seconds": ["type": "integer", "minimum": 1, "maximum": 12] as Object,
       "style": ["type": "string", "enum": ["automatic", "fade", "cut"]] as Object,
       "based_on": ["type":"string","description":"A delivered audition ID from this turn. Keep its performance and change only the requested controls. Omit when changing cues or handover style."],
       "advance_ms": ["type":"number","minimum":-15,"maximum":15,
          "description":"Optional DJ adjustment after automatic alignment. Positive plays the incoming attack earlier. Compare the same passage."] as Object,
       "focus": ["type": "string", "enum": ["start", "middle", "bass", "end"],
                 "description": "Center the clip on this part. Default bass targets the loop takeover if set, otherwise the incoming bass return."] as Object,
       "offset_seconds": ["type": "number", "description": "Optional clip start relative to the start of the blend. Overrides focus."] as Object,
       "bass_out": ["type": "number", "minimum": 0.2, "maximum": 0.8,
                    "description": "Fraction of overlap when outgoing bass reaches full cut. Defaults depend on the arrangement."] as Object,
       "bass_in": ["type": "number", "minimum": 0.5, "maximum": 0.95,
                   "description": "Fraction when incoming bass begins returning. Defaults depend on the arrangement. Must be at or after bass_out."] as Object]
    fields["fx"] = TransitionFX.schema(loop:mixPoints)
    if mixPoints {
      fields["mix_intents"] = MixIntent.directions(includingFX:false)
      fields["arrangement"] = MixArrangement.schema
      fields["loop"] = LoopRequest.schema
      fields["remove_loop"] = ["type":"boolean","description":"Remove the third deck from a previous take. Omit loop when true."]
    }
    return tool("audition_transition",
      "Hear a mixed excerpt of two supplied IDs. Use based_on to change a take. Wait for delivery before choosing via use_auditions." + (mixPoints ? " A third-deck loop needs at least 8 bars of matched overlap and alignment.expected_gap_ms within ±12 ms. loop.bass_swap gives it the lows. remove_loop compares without it." : ""),
      fields, ["from", "to", "seconds"])
  }
}
