import AVFoundation
import RadioBackend

// Saved pads contain source edits or instrument recipes, never model-supplied paths.
// Library cuts reopen from their source. Master cuts stay in RAM unless saved to repertoire.
final class RadioSampleBank: @unchecked Sendable {
  struct Cut: Codable, Equatable, Sendable {
    var key: String
    let name, id: String
    let stem: String?
    let start_seconds, seconds: Double
    let modified: Date?
    let size: Int?
    let title, artist: String
    var masterIDs: [String]?
    var patch: DrumPatch?
    var loop: DrumLoop?

    var isInstrument: Bool { patch != nil || loop != nil }
    var trackIDs: [String] {
      if let loop { return Array(Set(loop.sources.filter { $0.patch == nil }.map(\.id))).sorted() }
      return masterIDs ?? (patch == nil ? [id] : [])
    }

    var info: Object {
      var row: Object = ["key":key,"name":name,"id":id,"start_seconds":start_seconds,
                         "seconds":seconds,"title":title,"artist":artist]
      if let masterIDs {
        row["master_ids"] = masterIDs
        row["temporary"] = true
      }
      if isInstrument {
        row["id"] = nil
        row["kind"] = loop == nil ? "patch" : "pattern"
        row["source_ids"] = trackIDs
        if let loop {
          row["beats"] = loop.beats
          row["bpm"] = loop.bpm
          row["lanes"] = loop.lanes.map(\.name)
        }
      }
      row["stem"] = stem
      return row
    }
  }
  // Each station owns a bank. The station can save a consistent snapshot while
  // a background turn is working. The producer never touches this lock.
  private let lock = NSLock()
  struct Phrase: Codable, Sendable {
    let name: String
    let draft: PassageDraft
    let cuts: [Cut]
  }
  private var items: [Cut]
  private var scores: [Phrase]
  let recent = RecentMix()
  private var captured = [RadioSample]()
  var masterCuts: [RadioSample] { lock.withLock { captured } }

  func storeMaster(_ sample: RadioSample) {
    lock.withLock {
      captured.removeAll { $0.cut.key == sample.cut.key }
      if captured.count == 8 {
        let expired = captured.removeFirst().cut.key
        scores.removeAll { $0.cuts.contains { $0.key == expired } }
      }
      captured.append(sample)
    }
  }
  init(_ saved: [Cut] = [], phrases: [Phrase] = []) {
    items = Array(saved.suffix(64))
    scores = Array(phrases.suffix(16))
  }
  var phrases: [Phrase] { lock.withLock { scores } }
  var persistentPhrases: [Phrase] { phrases.filter { !$0.cuts.contains { $0.masterIDs != nil } } }

  func save(_ score: DeckPassage, as name: String) throws {
    guard (1...48).contains(name.count), !name.contains(where:{ $0.isNewline }),
          name == name.trimmingCharacters(in:.whitespacesAndNewlines) else {
      throw PlayerIssue("Use a phrase name of 1–48 characters without leading or trailing spaces.")
    }
    let phrase = Phrase(name:name,draft:score.draft,cuts:score.clips.compactMap { $0.sample?.cut })
    try lock.withLock {
      for cut in phrase.cuts where cut.masterIDs != nil {
        guard captured.contains(where:{ $0.cut.key == cut.key }) else {
          throw PlayerIssue("This master sample expired. Capture a new cut before saving this phrase.")
        }
      }
      scores.removeAll { $0.name == name }
      if scores.count >= 16 { scores.removeFirst() }
      scores.append(phrase)
    }
  }
  var saved: [Cut] { lock.withLock { items } }
  func store(_ cut: Cut) -> Cut {
    lock.withLock {
      if let match = items.firstIndex(where: {
        var other = $0
        other.key = cut.key
        return other == cut
      }) {
        let row = items.remove(at:match)
        items.append(row)
        return row
      }
      if items.count == 64 { items.removeFirst() }
      items.append(cut)
      return cut
    }
  }
}

struct RadioSample: Sendable {
  typealias Cut = RadioSampleBank.Cut
  var cut: Cut
  let frames: [SIMD2<Float>]
  let peak: Float
  let duration: Double
  var rhythm: DrumLoop.Rhythm?

  static func read(_ song: Song, name: String, stem: String?, start: Double, seconds: Double,
                   saved: Cut? = nil, stems: (URL)->[String:URL] = { StemSeparationService.radioStems(for:$0) }) throws -> Self {
    try Task.checkCancellation()
    let label = name.trimmingCharacters(in:.whitespacesAndNewlines)
    guard (1...40).contains(label.count), !label.contains(where: { $0.isNewline }),
          (0...86400).contains(start), (0.02...8).contains(seconds) else {
      throw PlayerIssue("Name the sample in 1–40 characters and cut 0.02–8 seconds at an exact source time.")
    }
    var url = song.url
    if let stem {
      guard ["vocals","drums","bass","instruments"].contains(stem), let source = stems(url)[stem] else {
        throw PlayerIssue("No cached \(stem) stem. Check layer_sources for available stems.")
      }
      url = source
    }
    // Library URLs can hold stale cached resource values after a file replacement.
    let stats = try FileManager.default.attributesOfItem(atPath:url.resolvingSymlinksInPath().path)
    let cut = Cut(key:saved?.key ?? "s-" + UUID().uuidString.prefix(10),name:label,id:song.id,stem:stem,
                  start_seconds:start,seconds:seconds,modified:stats[.modificationDate] as? Date,size:stats[.size] as? Int,
                  title:song.title,artist:song.artist)
    if let saved, saved != cut { throw PlayerIssue("The sample source changed. Check the recording and capture a new cut.") }
    let file = try PCMReader(url)
    let format = file.processingFormat
    let hz = format.sampleRate
    let offset = Int64((start*hz).rounded())
    let count = Int64((seconds*hz).rounded())
    let duration = Double(file.length)/hz
    guard offset <= file.length-count,
          let input = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:UInt32(count)) else {
      throw PlayerIssue("The sample must fit entirely in the recording.")
    }
    try file.readExcerpt(from:offset,into:input)
    guard input.frameLength == count else { throw PlayerIssue("Incomplete sample. Check the source file.") }
    let pcm: AVAudioPCMBuffer
    if hz == MixDeck.hz { pcm = input }
    else {
      guard let target = AVAudioFormat(standardFormatWithSampleRate:MixDeck.hz,channels:format.channelCount),
            let output = AVAudioPCMBuffer(pcmFormat:target,frameCapacity:UInt32((seconds*MixDeck.hz).rounded())),
            let converter = AVAudioConverter(from:format,to:target) else { throw PlayerIssue("Cannot resample the cut.") }
      var sent = false, error: NSError?
      let status = converter.convert(to:output,error:&error) { _, status in
        if sent { status.pointee = .endOfStream; return nil }
        sent = true
        status.pointee = .haveData
        return input
      }
      guard status != .error, output.frameLength+8 >= output.frameCapacity else {
        throw PlayerIssue("Incomplete sample conversion.")
      }
      pcm = output
    }
    guard let data = pcm.floatChannelData else { throw PlayerIssue("Cannot read sample channels.") }
    let right = data[format.channelCount == 1 ? 0 : 1]
    var audio = [SIMD2<Float>]()
    audio.reserveCapacity(Int(pcm.frameLength))
    var peak: Float = 0
    for i in 0..<Int(pcm.frameLength) {
      let x = SIMD2(data[0][i],right[i])
      guard x.x.isFinite, x.y.isFinite else { throw PlayerIssue("Invalid audio in sample.") }
      peak = max(peak,abs(x.x),abs(x.y))
      audio.append(x)
    }
    guard peak > 0.00001 else { throw PlayerIssue("This cut is silent. Try another source time.") }
    try Task.checkCancellation()
    return Self(cut:cut,frames:audio,peak:peak,duration:duration)
  }

  func preview(allowance: Int, offset: Double = 0, length: Double? = nil) throws -> AudioComparison.Passage {
    guard (0..<cut.seconds).contains(offset), length.map({ (0.02...12).contains($0) }) ?? true else {
      throw PlayerIssue("Choose a preview start inside this sample and a length of 0.02–12 seconds.")
    }
    let start = Int((offset*MixDeck.hz).rounded())
    let span = min(cut.seconds-offset,length ?? 12)
    let finish = min(frames.count,start+Int((span*MixDeck.hz).rounded()))
    guard finish > start else { throw PlayerIssue("Choose an earlier preview start.") }
    let seconds = Int(ceil(span))
    guard seconds <= allowance,
          let format = AVAudioFormat(standardFormatWithSampleRate:MixDeck.hz,channels:2),
          let pcm = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:UInt32(seconds*48000)),
          let data = pcm.floatChannelData else {
      throw PlayerIssue("A preview needs \(seconds) seconds of clip allowance. The cut can still be used locally.")
    }
    // The model's audio interface takes whole seconds. Pad with silence so
    // previews never disclose the recording beyond the chosen cut.
    pcm.frameLength = pcm.frameCapacity
    for i in 0..<Int(pcm.frameLength) {
      let x = start+i < finish ? frames[start+i] : .zero
      data[0][i] = x.x
      data[1][i] = x.y
    }
    let label = "Sample \(cut.key) · \(cut.name) · \(cut.title) · \(cut.stem ?? "full") · \(span)s at +\(offset)s"
    return AudioComparison.Passage(label:label,display:label,seconds:seconds,
      part:try AudioComparison.encode(pcm,seconds:seconds),trackIDs:cut.trackIDs,
      evidence:"\(label), \(span)s from \(cut.start_seconds+offset)s")
  }
}

// Hits use beats relative to this part. The clock always follows the lead.
// Preserve legacy pitch/speed coupling unless a duration or vocal mode is requested.
struct SamplePattern: Codable, Sendable, Equatable {
  struct Hit: Codable, Sendable, Equatable {
    let beat: Double
    var velocity: Float?
    var pitch: Int?
    var reverse: Bool?
    var gate: Double?
    var note: String?
    var from_cycle, until_cycle: Int?
    var duration_beats: Double?
    var keep_duration, preserve_formants: Bool?
    func plays(_ cycle: Int) -> Bool {
      cycle >= (from_cycle ?? 0) && cycle < (until_cycle ?? Int.max)
    }
  }
  let key: String
  var hits: [Hit]?
  var repeat_beats: Double?
  var swing: Double?
  var root: String?

  private static func midi(_ name: String) -> Int? {
    let chars = Array(name)
    guard (2...3).contains(chars.count), let octave = chars.last?.wholeNumberValue, (0...9).contains(octave),
          let natural = ["C":0,"D":2,"E":4,"F":5,"G":7,"A":9,"B":11][String(chars[0]).uppercased()] else { return nil }
    var value = (octave+1)*12+natural
    if chars.count == 3 {
      switch chars[1] {
      case "#","♯": value += 1
      case "b","♭": value -= 1
      default: return nil
      }
    }
    return value
  }

  func pitch(_ h: Hit) -> Int {
    guard let note = h.note else { return h.pitch ?? 0 }
    guard h.pitch == nil, let root, let base = Self.midi(root), let target = Self.midi(note) else { return Int.max }
    return target-base
  }
  var steps: [Hit] { hits ?? [Hit(beat:0)] }

  func time(_ h: Hit) -> Double {
    // Swing the off sixteenths towards a triplet. Leave hand-placed hits alone.
    let step = h.beat*4
    let off = abs(step.truncatingRemainder(dividingBy:2)-1) < 0.000001
    return h.beat + (off ? (swing ?? 0)/12 : 0)
  }
  func validate(length: Int) throws {
    let span = repeat_beats ?? Double(length)
    guard (1...64).contains(steps.count), (0...1).contains(swing ?? 0),
          (repeat_beats == nil || (0.25...64).contains(span)), span <= Double(length) else {
      throw PlayerIssue("Use 1–64 sample hits, swing 0–1 and a repeat of 0.25–64 beats within the part.")
    }
    if let root, Self.midi(root) == nil { throw PlayerIssue("Use a note with octave, such as C4, F#3 or Bb2.") }
    var last = -1.0
    let cycles = Int(ceil(Double(length)/span))
    for h in steps {
      if let duration = h.duration_beats, !(0.015625...64).contains(duration) || h.keep_duration == true {
        throw PlayerIssue("Choose duration_beats or keep_duration. Use 1/64–64 beats.")
      }
      let first = h.from_cycle ?? 0, stop = h.until_cycle ?? cycles
      guard first >= 0, first < stop, stop <= cycles,
            Double(first)*span+time(h) < Double(length) else {
        throw PlayerIssue("Use zero-based from_cycle and exclusive until_cycle inside the repeated part.")
      }
      guard (0..<span).contains(h.beat), time(h) < span, time(h)-last >= 1.0/64,
            (-12...12).contains(pitch(h)), (0...1).contains(h.velocity ?? 1),
            (0.015625...64).contains(h.gate ?? 1) else {
        throw PlayerIssue("Order sample hits within the cycle at least 1/64 beat apart. Use pitch −12…12 or note within an octave of root, velocity 0–1, gate 1/64–64 beats.")
      }
      last = time(h)
    }
    if repeat_beats != nil, let first = steps.first, span-last+time(first) < 1.0/64 {
      throw PlayerIssue("The last sample hit is too close to the next cycle.")
    }
  }
}
