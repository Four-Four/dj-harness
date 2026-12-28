import Foundation

/// Advice, never a pitch clamp. A gate can shorten a note without stretching
/// its source. A pitch change alone plays the source faster or slower.
struct SampleCheck {
  let pitch: Int
  let mode: String
  let duration: Double
  let audible: Double
  let change: Double
  let warning: String?

  init(_ cut: RadioSampleBank.Cut, pattern: SamplePattern, hit: SamplePattern.Hit, bpm: Double) {
    pitch = pattern.pitch(hit)
    let locked = hit.duration_beats != nil || hit.keep_duration == true || hit.preserve_formants == true
    let speed = pow(2,Double(pitch)/12)
    duration = hit.duration_beats.map { $0*60/bpm } ?? (locked ? cut.seconds : cut.seconds/speed)
    audible = min(duration,(hit.gate ?? .infinity)*60/bpm)
    change = cut.seconds/duration-1
    mode = !locked ? "varispeed" : hit.preserve_formants == true && pitch != 0 ? "solo voice" : "pitch lock"
    let vocal = cut.stem == "vocals"
    if hit.velocity == 0 || cut.patch != nil || cut.stem == "drums" {
      warning = nil
    } else if cut.loop != nil, abs(change) > 0.005 {
      warning = "Pattern clock changed. Tune its lanes instead to keep the groove in time."
    } else if vocal && abs(pitch) > (audible >= 0.4 ? 2 : 3) {
      warning = "Large vocal shift. Compare a native-pitch cut or a shorter syllable."
    } else if audible >= 0.4 && abs(pitch) > 3 {
      warning = "Large tonal shift. Try a closer source note or a shorter hit."
    } else if audible >= 0.4 && abs(change) > (vocal ? 0.04 : 0.06) {
      warning = locked ? "Large time stretch. Check consonants and attacks or recrop." :
        "Pitch changes speed. Check phrasing or try keep_duration."
    } else { warning = nil }
  }

  /// Compare the gated duration with the next trigger. Silence inside
  /// the source itself is audible in the preview but not part of this estimate.
  func repeatTiming(_ beats: Double, bpm: Double) -> Object {
    let period = beats*60/bpm
    let delta = (audible-period)*1000
    return ["beats":beats,"bpm":bpm,"period_s":RegionMap.rounded(period),
            "gap_ms":RegionMap.rounded(max(0,-delta)),"cut_off_ms":RegionMap.rounded(max(0,delta))]
  }

  var info: Object {
    var row: Object = ["semitones":pitch,"mode":mode,"duration_s":RegionMap.rounded(duration),
                       "speed_change_pct":RegionMap.rounded(change*100)]
    if audible < duration { row["gated_s"] = RegionMap.rounded(audible) }
    row["check"] = warning
    return row
  }
}

extension SamplePattern {
  func concern(_ cut: RadioSampleBank.Cut, bpm: Double) -> Object? {
    for hit in steps {
      let check = SampleCheck(cut,pattern:self,hit:hit,bpm:bpm)
      // Only flag a likely phrase fit. Sparse hits and explicit gates
      // usually leave space on purpose.
      if let span = repeat_beats, span == cut.sourceBeats, steps.count == 1,
         hit.beat == 0, hit.gate == nil, hit.velocity != 0,
         abs(check.audible-span*60/bpm) > 0.005 {
        var info = check.info
        info["repeat"] = check.repeatTiming(span,bpm:bpm)
        info["key"] = cut.key
        info["fit"] = "The cut and repeat differ. To fit the whole phrase, try duration_beats equal to repeat_beats."
        return info
      }
      if check.warning != nil {
        var info = check.info
        info["hit_beat"] = time(hit)
        info["key"] = cut.key
        return info
      }
    }
    return nil
  }
}

extension DrumLoop {
  // A flattened kit plays at pitch zero. Inspect the source hits inside it.
  var concerns: [Object] {
    lanes.compactMap { lane -> Object? in
      guard lane.gain != 0 else { return nil }
      let parts: [SliceLane.Part]
      if lane.order != nil {
        guard let edit = try? SliceLane(lane,from:sources,beats:beats,bpm:bpm,swing:swing) else { return nil }
        parts = edit.parts
      } else {
        parts = [.init(lane:lane,cut:sources.first(where:{ $0.key == lane.sound }))]
      }
      for part in parts {
        guard let cut = part.cut, let pattern = try? part.lane.pattern(beats:beats,swing:swing),
              var row = pattern.concern(cut,bpm:bpm) else { continue }
        row["lane"] = lane.name
        // A continuous run has an internal render key. Only return a
        // handle the DJ can actually use to revise the order.
        if lane.order != nil { row["key"] = nil; row["slice_set"] = lane.sound }
        return row
      }
      return nil
    }
  }
}

extension DeckPassage {
  /// Mark quarter-beat cells with an open fader and a scheduled source.
  /// Count even very short hits. A closed cell may still have an effect tail.
  var possibleGaps: [Object] {
    let frames = beat*MixDeck.hz
    var covered = Array(repeating:false,count:draft.length*4)
    for clip in clips {
      let p = clip.part
      let steps = (4*p.start)..<(4*p.end)
      if covered[steps].allSatisfy({ $0 }) { continue }
      let ranges = SampleSequence.activeRanges(in:clip,beat:beat)
      var fader = PassageAutomation(p,frames:frames)
      var hit = 0, gap = 0
      for i in steps where !covered[i] {
        let start = Int((Double(i)*frames/4).rounded())
        let end = Int((Double(i+1)*frames/4).rounded())
        var frame = (start+end)/2
        if let ranges {
          while hit < ranges.count && ranges[hit].upperBound <= start { hit += 1 }
          guard hit < ranges.count, ranges[hit].lowerBound < end else { continue }
          frame = (max(start,ranges[hit].lowerBound)+min(end,ranges[hit].upperBound))/2
        }
        let gate = clip.openings?.gain(frame,index:&gap) ?? 1
        covered[i] = fader.value(at:frame).bands.w*gate > 0.001
      }
    }
    var result = [Object]()
    var first = 0
    for i in 0...covered.count where i == covered.count || covered[i] {
      if i-first >= 8 {
        result.append(["start_beat":Double(first)/4,"end_beat":Double(i)/4,
                       "seconds":RegionMap.rounded(Double(i-first)*beat/4)])
        if result.count == 6 { break }
      }
      first = i+1
    }
    return result
  }

  /// Locate possible competition from the score so the DJ can choose where
  /// to listen. The offline meter then checks which parts actually sound.
  var layerChecks: [Object] {
    let frames = beat*MixDeck.hz
    let music = clips.indices.filter { i in
      let part = clips[i].part
      if part.stem == "drums" || part.stem == "bass" { return false }
      guard let loop = clips[i].sample?.cut.loop else { return true }
      return loop.lanes.contains { lane in
        guard lane.gain != 0 else { return false }
        let cut = loop.sources.first { $0.key == lane.sound || $0.slice?.set == lane.sound }
        if let voice = DrumPatch.Voice(rawValue:lane.sound) ?? cut?.patch?.voice {
          return voice == .bell || voice == .tone
        }
        return cut?.stem != "drums" && cut?.stem != "bass"
      }
    }
    guard music.count >= 3 else { return [] }
    var faders = draft.parts.map { PassageAutomation($0,frames:frames) }
    var vocals = draft.parts.map { DeckStems.automation($0,stem:.vocals,frames:frames) }
    var melody = draft.parts.map { DeckStems.automation($0,stem:.instruments,frames:frames) }
    var choices = [(beat:Int,parts:[Int],weight:Float)]()
    for t in 0..<draft.length {
      let frame = Int(((Double(t)+0.5)*frames).rounded())
      var parts = [Int](), power: Float = 0
      for i in music where draft.parts[i].start <= t && t < draft.parts[i].end {
        let bands = faders[i].value(at:frame).bands
        let gain = bands.y*bands.w*max(vocals[i].value(at:frame).bands.w,melody[i].value(at:frame).bands.w)
        if gain >= 0.35 { parts.append(i+1); power += gain }
      }
      if parts.count >= 3 { choices.append((t,parts,power)) }
    }
    var spots = [(beat:Int,parts:[Int])]()
    for choice in choices.sorted(by:{ $0.weight > $1.weight }) {
      if spots.contains(where:{ $0.parts == choice.parts || abs($0.beat-choice.beat) < 8 }) { continue }
      spots.append((choice.beat,choice.parts))
      if spots.count == 3 { break }
    }
    return spots.map { ["beat":$0.beat,"possible_musical_parts":$0.parts] }
  }

  var tuningChecks: [Object] {
    var rows = [Object]()
    for (i,clip) in clips.enumerated() {
      let p = clip.part
      if let sample = clip.sample, let pattern = p.sampler {
        var checks = sample.cut.loop?.concerns ?? []
        if let row = pattern.concern(sample.cut,bpm:bpm) { checks.insert(row,at:0) }
        for var row in checks.prefix(3) {
          row["part"] = i+1
          row["start"] = p.start
          rows.append(row)
        }
      } else if abs(clip.rate-1) > (p.stem == "vocals" ? 0.02 : 0.03) {
        rows.append(["part":i+1,"start":p.start,"tempo_change_pct":RegionMap.rounded((clip.rate-1)*100),
                     "check":"Pitch locked. Check stretched attacks and vocals in context."])
      }
    }
    return Array(rows.prefix(10))
  }
}

extension RadioSample {
  /// Compare with the simultaneous source, without uploading either signal.
  /// Correlation can indicate shared material but cannot prove a bad stem.
  func isolationReport(against original: RadioSample) -> Object {
    let n = min(frames.count,original.frames.count)
    var stem = 0.0, mix = 0.0, residual = 0.0, cross = 0.0
    for i in 0..<n {
      let s = SIMD2<Double>(frames[i]), m = SIMD2<Double>(original.frames[i]), rest = m-s
      stem += (s*s).sum()
      mix += (m*m).sum()
      residual += (rest*rest).sum()
      cross += (s*rest).sum()
    }
    let relative = 10*log10(max(stem,1e-12)/max(mix,1e-12))
    var result: Object = ["db_relative_to_mix":RegionMap.rounded(relative)]
    if residual > mix*0.0001 && stem > 0 {
      let correlation = cross/sqrt(stem*residual)
      result["correlation_with_remainder"] = RegionMap.rounded(correlation)
      if abs(correlation) > 0.45 { result["check"] = "Shared signal with the remainder. Hear the isolated cut before exposing it." }
    }
    if relative < -24 { result["check"] = "Weak compared with the source. Check for bleed or choose a clearer moment." }
    return result
  }

  var levelReport: Object {
    let rms = sqrt(frames.reduce(0.0) { $0 + Double(($1*$1).sum()) } / Double(2*max(1,frames.count)))
    let db = 20*log10(max(1e-6,rms))
    var report: Object = ["peak":RegionMap.rounded(Double(peak)),"rms_dbfs":RegionMap.rounded(db)]
    if let stem = cut.stem {
      report["stem"] = stem
      if db < -42 { report["check"] = "Very quiet stem. Check for leakage before boosting it." }
    }
    return report
  }

  /// Use the same clock, kernel, envelope, gate and voice processing as live
  /// playback. The preview has no access to audio outside the stored cut.
  func audition(_ hit: SamplePattern.Hit, root: String?, bpm: Double,
                repeatBeats: Double? = nil) throws -> (RadioSample,SampleCheck) {
    guard hit.beat == 0, hit.from_cycle == nil, hit.until_cycle == nil, (40...300).contains(bpm) else {
      throw PlayerIssue("Use one hit at beat 0 without cycle limits. Choose 40–300 bpm.")
    }
    let pattern = SamplePattern(key:cut.key,hits:[hit],repeat_beats:repeatBeats,root:root)
    try pattern.validate(length:64)
    let check = SampleCheck(cut,pattern:pattern,hit:hit,bpm:bpm)
    let length = repeatBeats.map { $0*2 } ?? (check.audible*bpm/60)
    let beats = max(1,Int(ceil(length)))
    let sequence = try SampleSequence(self,pattern:pattern,start:0,end:beats,beat:60/bpm)
    // Read across the first retrigger even for a long cycle. The same
    // sequence and envelopes run on deck 5. No need to render the whole loop.
    var window = 0..<sequence.lastFrame
    if let repeatBeats {
      let boundary = Int((repeatBeats*(60/bpm*MixDeck.hz)).rounded())
      let side = min(Int(MixDeck.hz),boundary)
      window = boundary-side..<boundary+side
    }
    var result = [SIMD2<Float>]()
    result.reserveCapacity(window.count)
    for frame in window {
      if frame % 4096 == 0 { try Task.checkCancellation() }
      result.append(sequence.sample(frame))
    }
    let peak = try Self.checkedPeak(result,allowSilence:repeatBeats != nil)
    return (Self(cut:cut,frames:result,peak:peak,duration:Double(window.count)/MixDeck.hz),check)
  }
}
