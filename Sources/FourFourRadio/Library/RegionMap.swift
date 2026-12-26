import Foundation
import RadioBackend

extension Director {
  var regionTool: Object {
    tool("inspect_region",
      "Map a known recording locally. Choose start_seconds (round down to its bar) or start_bar (1 = first downbeat). Up to 64 bars per page, default 16. Includes voice intervals when known, stem balance, phrase and cue details. No audio upload.",
      ["id":["type":"string"],"start_seconds":["type":"number","minimum":0] as Object,
       "start_bar":["type":"integer","minimum":1,"maximum":100000] as Object,
       "bars":["type":"integer","minimum":1,"maximum":64] as Object,
       "group_bars":["type":"integer","enum":[1,2,4,8] as [Int]] as Object],["id"])
  }
}

enum RegionMap {
  static func rounded(_ t: Double) -> Double { (t*1000).rounded()/1000 }

  static func inspect(_ song: Song, args: Object,
                      stems: (URL)->[String:URL] = { StemSeparationService.radioStems(for:$0) }) throws -> Object {
    let file = try PCMReader(song.url)
    let duration = Double(file.length)/file.processingFormat.sampleRate
    let grid = BeatAnalysis.grid(for:song)
    let input = RadioPlacementInput(song:song,duration:duration,beats:grid)
    let placement = try input.prepare(cachedOnly:true)
    let clock = RegionClock(song,grid.filter(\.downbeat).map(\.time),placement)
    let hasGrid = clock.hasGrid, timed = clock.timed, down = clock.down, bpm = clock.bpm
    let hasTempo = clock.hasTempo
    func boundary(_ n: Int) -> Double { clock.boundary(n) }
    let decoder = JSONDecoder()
    struct Options: Decodable {
      var start_seconds: Double?
      var start_bar, bars, group_bars: Int?
    }
    guard let options = try? decoder.decode(Options.self,from:JSONSerialization.data(withJSONObject:args)),
          options.start_seconds == nil || options.start_bar == nil,
          (1...100000).contains(options.start_bar ?? 1), (0..<duration).contains(options.start_seconds ?? 0),
          (1...64).contains(options.bars ?? 16), [1,2,4,8].contains(options.group_bars ?? 1) else {
      throw PlayerIssue("Use start_seconds or start_bar, 1–64 bars and groups of 1, 2, 4 or 8.")
    }
    var first = options.start_bar ?? 1
    if let t = options.start_seconds {
      if hasGrid {
        first = max(1,down.prefix { $0 <= t+0.0001 }.count)
        if t > down.last! { first += Int((t-down.last!)/(down.last!-down[down.count-2])) }
      }
      else if let bar = placement?.listeningPosition(at:t)?.bar { first = bar }
      else { first = Int(t/(hasTempo ? 240/bpm : 2))+1 }
    }
    let count = options.bars ?? 16
    let group = options.group_bars ?? (count > 32 ? 4 : count > 16 ? 2 : 1)
    guard first <= 100000-count else { throw PlayerIssue("Region is outside the recording.") }
    let a = max(0,boundary(first)), b = min(duration,boundary(first+count))
    guard a < b, b-a <= 400 else { throw PlayerIssue("Choose an earlier or shorter region.") }
    let mix = try RegionAudio(file,start:a,end:b,tonal:true)
    var sources = [String:RegionAudio](), issues = [String]()
    let paths = stems(song.url)
    for stem in StemLane.allCases {
      let key = stem.rawValue
      guard let url = paths[key] else { continue }
      do {
        let reader = try PCMReader(url)
        guard abs(Double(reader.length)/reader.processingFormat.sampleRate-duration) <= 0.05 else {
          issues.append(key + " has a different duration")
          continue
        }
        sources[key] = try RegionAudio(reader,start:a,end:b)
      } catch {
        try Task.checkCancellation()
        issues.append("Cannot measure " + key)
      }
    }
    var voices: RegionVoices?
    if let stem = sources["vocals"] {
      voices = RegionVoices(spans:stem.vocalSpans,source:"vocal stem level, 0.1 s bins")
    } else { voices = RegionVoices.from(song,placement:placement) }
    var result: Object = ["id":song.id,"start_seconds":rounded(a),"end_seconds":rounded(b),
      "grid":hasGrid ? "recording downbeats" : placement != nil ? "analysed meter" :
        hasTempo ? "estimated from BPM, phase unknown" : "2 second windows, meter unknown",
      "units":"Source seconds. Low = 130 Hz low-pass RMS. Attack counts and dominant pitch classes are estimates. Loop candidates need listening."]
    if hasGrid, first+count > down.count { result["grid_end_extrapolated_after_seconds"] = rounded(down.last!) }
    if let voices {
      let intervals = voices.spans.filter { $0.overlaps(a..<b) }
      result["vocal_spans_seconds"] = intervals.prefix(48).map { [rounded(max(a,$0.lowerBound)),rounded(min(b,$0.upperBound))] }
      if intervals.count > 48 { result["more_vocal_spans"] = true }
    }
    result["voice_source"] = voices?.source ?? "unknown"
    let levels = sources.mapValues { RegionAudio.levels($0.bins[...]) }
    if !levels.isEmpty {
      let full = RegionAudio.levels(mix.bins[...])
      result["stem_levels_dbfs"] = levels.mapValues { ["rms":$0.rms,"low":$0.low] }
      for (name,value) in levels where value.rms < max(-65,full.rms-30) {
        issues.append(name + " is quiet in this region")
      }
      if let d = levels["drums"], let bass = levels["bass"], d.low > -55, d.low > bass.low+6 {
        issues.append("Drums carry more low end than the bass stem here.")
      }
    }
    if !issues.isEmpty { result["warnings"] = issues.sorted() }
    var rows = [Object](), cues = [Object](), loops = [Object]()
    var prev: (rms:Double,low:Double)?
    var prevNote: String?, prevSection: String?
    for i in 0..<count {
      let start = max(a,boundary(first+i)), end = min(b,boundary(first+i+1))
      guard start < end else { break }
      let slice = mix.slice(start,end)
      let level = RegionAudio.levels(slice)
      let position = placement?.listeningPosition(at:start+0.001)
      var changes = [String]()
      if let section = position?.currentSection, section != prevSection { changes.append(section) }
      if let prev {
        if abs(level.low-prev.low) >= 6 && max(level.low,prev.low) > -55 {
          changes.append(level.low > prev.low ? "low rises" : "low falls")
        }
        if abs(level.rms-prev.rms) > 5 { changes.append(level.rms > prev.rms ? "level rises" : "level falls") }
      }
      if !changes.isEmpty {
        cues.append(["seconds":rounded(start),"changes":changes])
      }
      prev = level
      prevSection = position?.currentSection
      if !timed, (hasGrid || placement != nil), i+4 <= count, boundary(first+i+4) <= b+0.001,
         i%4 == 0, (voices?.seconds(start,boundary(first+i+4)) ?? 0) < 0.2 {
        let bars = (0..<4).map { k in mix.slice(boundary(first+i+k),boundary(first+i+k+1)) }
        let power = bars.map { RegionAudio.levels($0).rms }
        let hits = bars.map { $0.filter(\.attack).count }
        if power.min()! > -45, power.max()!-power.min()! < 4, hits.min()! > 0,
           hits.max()!-hits.min()! <= 3 {
          loops.append(["cue_seconds":rounded(start),"beats":16,"voice_checked":voices != nil])
        }
      }
      guard i%group == 0 else { continue }
      let stop = min(b,boundary(first+min(i+group,count)))
      let span = mix.slice(start,stop)
      let value = RegionAudio.levels(span)
      var row: Object = ["start_seconds":rounded(start),"end_seconds":rounded(stop),
                         "rms_dbfs":value.rms,"low_dbfs":value.low,
                         "attacks":span.filter(\.attack).count]
      if !timed { row["bar"] = first+i }
      row["section"] = position?.currentSection
      if let drums = sources["drums"] { row["drum_dbfs"] = RegionAudio.levels(drums.slice(start,stop)).rms }
      if let bass = sources["bass"] { row["bass_stem_dbfs"] = RegionAudio.levels(bass.slice(start,stop)).rms }
      if let voices { row["vocal_seconds"] = rounded(voices.seconds(start,stop)) }
      let pitches = span.compactMap(\.pitch)
      let top = (0..<12).map { n in pitches.filter { $0 == n }.count }
      if let high = top.max(), high >= 3, high*4 >= span.count, let k = top.firstIndex(of:high) {
        let note = ["C","C#","D","Eb","E","F","F#","G","Ab","A","Bb","B"][k]
        row["dominant_pitch_class"] = note
        row["pitch_share"] = rounded(Double(high)/Double(span.count))
        if let prevNote, prevNote != note { row["pitch_change"] = true }
        prevNote = note
      } else { prevNote = nil }
      rows.append(row)
    }
    result["windows"] = rows
    result["changes"] = Array(cues.prefix(24))
    result["loop_candidates"] = loops
    result["phrase_confidence"] = placement?.listeningPosition(at:a)?.confidence
    if b < duration-0.001 { result["next_start_bar"] = first+count }
    return result
  }
}
