import AVFoundation
import CryptoKit

/// The comparison only sends tracks shown at confirmation. The library explorer
/// shares the encoder, with its own explicit per-session audio allowance.
enum AudioComparison {
  static let limit = 10
  static let secondsPerTrack = 12
  // At 24 kHz, 16-bit mono, 72 seconds is 4.61 MB of base64 before JSON.
  static let batchLimit = 72

  private static let sampleRate = 24_000
  private static let pcmPrefix = "data:audio/pcm;base64,"

  /// The provider gets a fresh, stateless conversation on every request.
  /// Keep the position and identity of earlier audio in that conversation,
  /// without retaining the waveform or charging for it again.
  struct Batch {
    private var sources = [String: (ids: [String], evidence: String, origin: Passage.Origin)]()
    private var parts = [Object]()
    private var clips = [(id: String, label: String, display: String, seconds: Int, silent: Bool)]()
    var seconds: Int { clips.reduce(0) { $0 + $1.seconds } }

    init(_ passages: [Passage], turn: Int) throws {
      // Measure the outgoing data independently of the allowance counter.
      for passage in passages {
        let part = passage.part
        guard part["type"] as? String == "input_audio",
              let format = part["format"] as? Object,
              format["type"] as? String == "audio/pcm", format["sample_rate"] as? Int == sampleRate,
              let url = part["audio_url"] as? String, url.hasPrefix(pcmPrefix),
              let pcm = Data(base64Encoded: String(url.dropFirst(pcmPrefix.count))),
              (1...12).contains(passage.seconds), pcm.count == passage.seconds * sampleRate * 2 else {
          throw PlayerIssue("Cannot verify the prepared audio clip.")
        }
        let id = "c\(turn)_\(clips.count + 1)"
        if !passage.trackIDs.isEmpty { sources[id] = (passage.trackIDs, passage.evidence, passage.origin) }
        clips.append((id, passage.label, passage.display, passage.seconds, !pcm.contains { $0 != 0 }))
        parts.append(["type":"input_text", "text":"\(id) · \(passage.label)"])
        parts.append(part)
      }
    }

    func inputs(after turns: [Object]) -> [Object] {
      guard !clips.isEmpty else { return turns }
      var prompt = """
        Listen now. Only this reply has the audio above. Include clip_reports in an existing tool call that supports it, keyed by the clip IDs above. Give one short public observation per clip about what you hear, or say unclear or unavailable if you cannot tell. Judge each new clip independently of older reports. Never infer sound from timing. Save useful findings in your notes. No extra call is needed.
        """
      if sources.values.contains(where: { $0.origin.isMaster }) {
        prompt += " For the presented master, mention any audible detail worth repeating or changing in a later mix. Leave uncertain findings open."
      }
      return turns + [["role":"user", "content":parts + [["type":"input_text", "text":prompt]]]]
    }

    // Clip IDs belong in the message. Putting them in the schema rewrites
    // the beginning of the prompt on every listen, including the next turn.
    static func reportingTools(_ original: [Object]) -> [Object] {
      let field: Object = ["type":"object", "description":"Only for audio in this request. Map each clip ID to a short listening observation.",
                           "additionalProperties":["type":"string", "maxLength":240] as Object]
      return original.map { tool in
        guard let name = tool["name"] as? String,
              ["listen","compare_stems","review_performance","revise_passage","repertoire","find_passages","inspect_region","compare_transitions","audition_transition","rehearse_passage","check_handoff","groovebox","sample_bank","compose_passage","arrange_set","schedule_passage","save_note","connect_tracks","save_handoff","choose_tracks","reply"].contains(name),
              var schema = tool["parameters"] as? Object, var fields = schema["properties"] as? Object else { return tool }
        var tool = tool
        fields["clip_reports"] = field
        schema["properties"] = fields
        tool["parameters"] = schema
        return tool
      }
    }

    // Insert this only after a successful response, immediately before that
    // response's blocks. A transport success alone says nothing about hearing.
    var history: [Object] {
      guard !clips.isEmpty else { return [] }
      let labels = clips.map { "\($0.id) · \($0.label)" }.joined(separator: "\n")
      let message = """
        Audio history. The next response was made with these clips attached. The app omits past audio to avoid repeat uploads. Use observations from that response, including clip_reports. Don't retract a finding solely because an older clip is now absent. If evidence was unclear, leave it unverified or request another listen.
        \(labels)
        """
      return [["role":"user", "content":message]]
    }

    private func reports(_ blocks: [Object]) -> [String:String] {
      var reports = [String:String]()
      for block in blocks where block["type"] as? String == "function_call" {
        guard let raw = block["arguments"] as? String,
              let args = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object,
              let notes = args["clip_reports"] as? [String:String] else { continue }
        reports.merge(notes) { first, _ in first }
      }
      return reports
    }

    // Only a reply to the actual audio can supply a handoff observation.
    // Clip IDs are local to this batch. The monitor checks the original UUID.
    func reportHandoffs(_ blocks: [Object], to monitor: MixMonitor) {
      let notes = reports(blocks)
      for clip in clips where !clip.silent {
        guard case .master(let id?) = sources[clip.id]?.origin else { continue }
        monitor.reviewed(id,observation:notes[clip.id].map(DJTurn.clean)?.nonempty)
      }
    }

    // Only use reports attached to the response that received the audio.
    // The Mac supplies IDs and cue positions. No audio enters the notebook.
    func remember(_ blocks: [Object], in memory: MusicMemory) throws {
      let observations = reports(blocks)
      for clip in clips where !clip.silent {
        guard let source = sources[clip.id], let report = observations[clip.id],
              let text = DJTurn.clean(report).nonempty else { continue }
        let detail = source.evidence + " · \(clip.seconds)s"
        let signature = try JSONEncoder().encode(source.ids + [detail])
        let digest = SHA256.hash(data: signature).prefix(12).map { String(format: "%02x", $0) }.joined()
        let kind = source.origin.isMaster ? "presented" : (source.ids.count == 2 ? "audition" : "recording")
        _ = try memory.save(["key":"DJ clip " + digest, "text":String(text.prefix(480)),
          "track_ids": source.ids, "source":"DJ excerpt · " + detail,
          "tags":["listening",kind]], known:Set(source.ids))
      }
    }

    func log(_ blocks: [Object], turn: Int, to sink: DirectorMessage.Sink?) async {
      guard let sink, !clips.isEmpty else { return }
      let reports = reports(blocks)
      for clip in clips {
        let signal = clip.silent ? " · Silent audio" : ""
        let report = reports[clip.id]?.trimmingCharacters(in: .whitespacesAndNewlines).nonempty
          .map { "DJ report · " + String($0.prefix(240)) } ?? "No listening report"
        await sink(.init(turn, RadioIdentity.title, "Clip sent", "\(clip.display)\(signal)\n\(report)"))
      }
    }
  }

  // A model can accept audio while its authentication route cannot.
  // https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations
  static let requirement = "Music clips require GPT-6.3 Astra with an OpenAI API key. API usage is billed separately."

  static func canSendClips(_ provider: Provider, _ model: String, _ access: DirectorAccess) -> Bool {
    access == .apiKey && isAstra(provider, model)
  }

  static func isAstra(_ provider: Provider, _ model: String) -> Bool {
    provider == .openAI && model.wholeMatch(of: #/gpt-6\.3-astra(?:-\d{4}-\d{2}-\d{2})?/#) != nil
  }

  static func candidates(in library: Catalog, model: String, effort: DescriptionEffort) -> [Song] {
    Array(library.songs.lazy.filter { song in
      guard song.duration >= 30, library.material[song.id] == nil,
            let profile = library.graph.profiles[song.id], profile.audioComparison == nil,
            let original = profile.interpretation else { return false }
      return original.basis == "inferred" && original.model == model &&
        (original.requestedEffort ?? .automatic) == effort
    }.prefix(limit))
  }

  /// Use the same three positions as the local scan. Decode and convert in memory.
  /// Inline PCM carries no filename, embedded tags or artwork.
  static func clips(_ song: Song) throws -> [Object] {
    let file = try PCMReader(song.url)
    guard Double(file.length) / file.processingFormat.sampleRate >= 30 else {
      throw PlayerIssue("Cannot prepare three clips for \(song.title).")
    }
    var parts: [Object] = [["type": "input_text", "text": "Audio for \(song.id) in order at 10%, 50%, 90%."]]
    for fraction in TrackInspection.samplePositions {
      let start = Int64(Double(file.length) * fraction) - Int64(file.processingFormat.sampleRate * 2)
      parts.append(try clip(file, frame: start, seconds: 4))
    }
    return parts
  }

  static func clip(_ file: PCMReader, frame: Int64, seconds: Int) throws -> Object {
    try Task.checkCancellation()
    let rate = file.processingFormat.sampleRate
    guard (1...12).contains(seconds), frame >= 0 else { throw PlayerIssue("Invalid clip range.") }
    let frames = Int64(rate * Double(seconds))
    guard frame <= file.length - frames,
          let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(frames))
    else { throw PlayerIssue("Cannot prepare this excerpt.") }
    try file.readExcerpt(from: frame, into: input)
    guard input.frameLength == frames else { throw PlayerIssue("Incomplete excerpt.") }
    return try encode(input, seconds: seconds)
  }

  static func encode(_ input: AVAudioPCMBuffer, seconds: Int) throws -> Object {
    let outputRate = sampleRate
    let count = outputRate * seconds
    guard let mono = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(outputRate),
                                   channels: 1, interleaved: false),
          let output = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: UInt32(count)),
          let converter = AVAudioConverter(from: input.format, to: mono)
    else { throw PlayerIssue("Cannot prepare this excerpt.") }
    var sent = false
    var error: NSError?
    let status = converter.convert(to: output, error: &error) { _, status in
      if sent { status.pointee = .endOfStream; return nil }
      sent = true
      status.pointee = .haveData
      return input
    }
    guard status != .error, output.frameLength == count, let samples = output.int16ChannelData?[0]
    else { throw PlayerIssue("Cannot convert this excerpt.") }
    let data = Data(bytes: samples, count: count * MemoryLayout<Int16>.size)
    return ["type": "input_audio", "audio_url": pcmPrefix + data.base64EncodedString(),
            "format": ["type": "audio/pcm", "sample_rate": outputRate] as Object]
  }
}

extension AudioComparison {
  struct Passage {
    let label: String
    let display: String
    let seconds: Int
    let part: Object
    var trackIDs: [String] = []
    var evidence = ""
    enum Origin {
      case source, master(UUID?)
      var isMaster: Bool {
        if case .master = self { return true }
        return false
      }
    }
    var origin: Origin = .source
  }

  static func listen(_ args: Object, remaining: Int, eligible: (String) -> Song?) throws
    -> (result: Object, clip: Passage?) {
    guard remaining > 0, let id = args["id"] as? String, let song = eligible(id),
          let start = args["start_seconds"] as? Double, start.isFinite, start >= 0,
          let seconds = args["seconds"] as? Int, (1...12).contains(seconds), seconds <= remaining
    else {
      return (["error": "Check the supplied ID, position and clip allowance.", "seconds_left": remaining], nil)
    }
    do {
      let part = try autoreleasepool {
        let file = try PCMReader(song.url)
        guard let frame = Int64(exactly: (start * file.processingFormat.sampleRate).rounded(.down)) else {
          throw PlayerIssue("Invalid clip position.")
        }
        return try clip(file, frame: frame, seconds: seconds)
      }
      let label = "Music clip · \(id) · \(start)s · length \(seconds)s"
      let display = "Music clip · \(song.title.prefix(80)) · \(seconds)s at \(radioTime(start))"
      return (["attached": id, "start_seconds": start, "length_seconds": seconds, "seconds_left": remaining - seconds],
              Passage(label: label, display: display, seconds: seconds, part: part, trackIDs: [id],
                      evidence: String(format: "start %.2fs", start)))
    } catch is CancellationError { throw CancellationError() }
    catch { return (["error": "Clip unavailable at this position.", "duration_seconds": song.duration], nil) }
  }
}
