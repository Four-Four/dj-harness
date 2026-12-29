// SPDX-License-Identifier: MIT
import AVFoundation

extension StemSet {
  static let brief = """
    request_stems prepares music locally while you work. Use id or up to \(StemAllowance.capacity) ids. stem_worker reports the separate local processing allowance in seconds and outstanding jobs, including automatic upgrades. Cached stems remain available when the allowance runs out. Check progress with the same arguments and check_only:true. Default requests prepare the preferred_separator even if old Demucs stems exist. A full-track upgrade becomes the default for new parts once ready. Older parts stay usable during preparation. Use model "original" or stem_set "original" for the original stem service. Other choices are in separation_models. htdemucs_ft has four specialists. bs_roformer also isolates guitar, piano and other. mel_roformer separates vocals from instrumental. sam_audio extracts a described sound as a mono target. For it supply target (e.g. "the short brass stab"), start_seconds and seconds. All four accept a specific 0.1–24s window for quick sampling. Omit both times for a complete track except with sam_audio.
    Request likely tracks together in ids. The player makes space for the batch by removing least recently used separations. Active and saved parts stay protected. On a capacity error use an existing version or request a short excerpt.
    layer_sources lists cached stem_sets. Keep the returned stem_set with the stem name in sample_bank or a deck part. You can also use stem_set with stem_moves on a four-part set. Keep cues within its source window. compare_stems can compare versions at the same cue or different tracks and times. Set id and start_seconds globally or on each choice (use cue_seconds from layer_sources as start_seconds). Use listen:true when audio is available to hear a level-matched sequence. Very quiet results have limited boost. For example, compare two vocals with choices [{"stem":"vocals"},{"stem":"vocals","stem_set":"RETURNED_KEY"}]. Judge the sound yourself, in isolation or in the arrangement. On a small local test BS-RoFormer best retained isolated singing, speech and drums. Check synth bleed against FT. Mel can lose backing singers. SAM can miss singing entirely. Try a short concrete description and verify the result. Decide by ear when possible. Any method, including the original mix, is available to you.
    """

  static func request(_ args: Object) throws -> Self? {
    if args["model"] == nil || ["default","original"].contains(args["model"] as? String ?? "") {
      guard args["target"] == nil, args["start_seconds"] == nil, args["seconds"] == nil else {
        throw PlayerIssue("Specify a separation model to prepare a window or target.")
      }
      return nil
    }
    return try Self(args)
  }
}

extension Director {
  func stemComparisonTool(audio: Bool) -> Object {
    var fields: Object = [
      "id":["type":"string"], "start_seconds":["type":"number","minimum":0] as Object,
      "seconds":["type":"number","minimum":0.1,"maximum":8] as Object,
      "choices":["type":"array","minItems":2,"maxItems":6,
        "items":["type":"object","additionalProperties":false,"required":["stem"],
          "properties":["id":["type":"string"],"start_seconds":["type":"number","minimum":0] as Object,
                        "stem_set":["type":"string"],"stem":["type":"string","enum":StemSet.parts+["full"]] as Object] as Object] as Object] as Object
    ]
    if audio { fields["listen"] = ["type":"boolean","description":"Send one sequence. Total clip time rounds up to the next second."] }
    return tool("compare_stems","Compare 2–6 sources in order. Each choice needs id and start_seconds or inherits them from the top level. Use a returned stem_set with stem, omit it for the current default, use original for old stems or stem full for the source mix. Local measurements only unless listen is true.",
                fields,["choices","seconds"])
  }
}

extension PassageStudio {
  private struct Comparison: Decodable {
    struct Choice: Decodable, Hashable {
      let stem: String
      let stem_set: String?
      var id: String?
      var start_seconds: Double?
    }
    let id: String?
    let choices: [Choice]
    let start_seconds: Double?
    let seconds: Double
    let listen: Bool?
  }

  func compareStems(_ args: Object, library: Catalog, active: [String:Song], allowance: Int,
                    known: (String)->Bool) async throws -> (String,AudioComparison.Passage?) {
    guard let request = try? JSONDecoder().decode(Comparison.self,from:JSONSerialization.data(withJSONObject:args)),
          (2...6).contains(request.choices.count), (0.1...8).contains(request.seconds) else {
      throw PlayerIssue("Supply 2–6 distinct choices and 0.1–8 seconds per choice.")
    }
    let duration = request.seconds
    struct Location: Hashable { let id: String; let start: Double }
    struct Item { let song: Song; let location: Location; let choice: Comparison.Choice }
    var seen = Set<Comparison.Choice>()
    // Validate every requested source before opening the first file.
    let items = try request.choices.map { input -> Item in
      guard let id = input.id ?? request.id, known(id) || sources.contains(id),
            let song = active[id] ?? library.byID[id],
            let start = input.start_seconds ?? request.start_seconds, (0...86400).contains(start),
            input.stem == "full" ? input.stem_set == nil : StemSet.parts.contains(input.stem) else {
        throw PlayerIssue("Each choice needs a known id, start_seconds and an available stem. Omit stem_set for full.")
      }
      guard !song.mixIntent.protected.contains(where:{ $0.overlaps(start..<(start+duration)) }) else {
        throw PlayerIssue("Choose a window outside the protected section of \(id).")
      }
      var choice = input
      choice.id = id
      choice.start_seconds = start
      guard seen.insert(choice).inserted else { throw PlayerIssue("Use distinct choices.") }
      return Item(song:song,location:Location(id:id,start:start),choice:choice)
    }
    let listen = request.listen == true
    let frames = Int((duration*MixDeck.hz).rounded())
    let total = Int(ceil(Double(frames*request.choices.count)/MixDeck.hz))
    guard !listen || total <= allowance else {
      throw PlayerIssue("This comparison needs \(total) clip seconds. Shorten it or omit listen for local analysis.")
    }
    return try await Self.prepare { () throws -> (String,AudioComparison.Passage?) in
      var originals = [Location:RadioSample]()
      let samples = try items.map { item -> RadioSample in
        try Task.checkCancellation()
        let loc = item.location, choice = item.choice
        let original = try originals[loc] ?? RadioSample.read(item.song,name:"Full",stem:nil,start:loc.start,seconds:duration,allowSilence:true)
        originals[loc] = original
        if choice.stem == "full" { return original }
        return try RadioSample.read(item.song,name:"Compare",stem:choice.stem,start:loc.start,seconds:duration,stemSet:choice.stem_set,allowSilence:true)
      }
      var rows = [Object]()
      // Match playback loudness for comparison only. Leave cached levels and
      // pad playback untouched. Never boost digital silence or a tiny leak.
      let levels = samples.map { sample in
        Float(sqrt(sample.frames.reduce(0.0) { $0 + Double(($1*$1).sum()) } / Double(frames*2)))
      }
      var target: Float = 0.12
      for (level,sample) in zip(levels,samples) where level > 0.00001 {
        target = min(target,0.9*level/max(sample.peak,0.0001))
      }
      let format = AVAudioFormat(standardFormatWithSampleRate:MixDeck.hz,channels:2)
      let capacity = UInt32(Double(total)*MixDeck.hz)
      let buffer = listen ? format.flatMap { AVAudioPCMBuffer(pcmFormat:$0,frameCapacity:capacity) } : nil
      if let buffer, let channels = buffer.floatChannelData {
        buffer.frameLength = buffer.frameCapacity
        for ch in 0..<2 { channels[ch].update(repeating:0,count:Int(buffer.frameLength)) }
      }
      for (i,sample) in samples.enumerated() {
        try Task.checkCancellation()
        let loc = items[i].location, choice = items[i].choice
        var row: Object = ["part":i+1,"id":loc.id,"start_seconds":loc.start,"stem":choice.stem,"levels":sample.levelReport]
        if choice.stem != "full", let original = originals[loc] {
          row["stem_set"] = sample.cut.stem_set ?? "original"
          row["isolation"] = sample.isolationReport(against:original)
        }
        if let channels = buffer?.floatChannelData {
          let gain = min(4,target/max(levels[i],0.00001))
          row["preview_gain"] = gain
          row["at_second"] = Double(i*frames)/MixDeck.hz
          guard abs(sample.frames.count-frames) <= 8 else { throw PlayerIssue("Incomplete comparison.") }
          for t in 0..<min(frames,sample.frames.count) {
            let edge = min(1,Float(min(t,frames-1-t))/144)
            let x = sample.frames[t]*(gain*edge)
            channels[0][i*frames+t] = x.x
            channels[1][i*frames+t] = x.y
          }
        }
        rows.append(row)
      }
      var response:Object = ["seconds_each":request.seconds,"in_order":rows]
      if originals.count == 1 { response["source_seconds"] = items.first?.location.start }
      if !listen { return (try Director.json(response),nil) }
      guard let buffer else { throw PlayerIssue("Cannot allocate a comparison.") }
      var ids = [String]()
      let order = items.map { item -> String in
        let loc = item.location, choice = item.choice
        if !ids.contains(loc.id) { ids.append(loc.id) }
        let part = choice.stem == "full" ? "full" : (choice.stem_set ?? "default") + "/" + choice.stem
        return "\(item.song.title.prefix(70)) at \(loc.start)s · " + part
      }
      let label = "\(duration)s each · " + order.joined(separator:" → ")
      response["seconds_left"] = allowance-total
      return (try Director.json(response),AudioComparison.Passage(label:label,display:label,seconds:total,
        part:try AudioComparison.encode(buffer,seconds:total),trackIDs:ids,evidence:label))
    }
  }
}
