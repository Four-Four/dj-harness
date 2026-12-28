// SPDX-License-Identifier: MIT
import Foundation
import CryptoKit

/// A beat edit is resolved once. Saved pads retain the actual source times
/// even if a later library import changes the beat grid.
struct BeatCuts {
  let timing: String
  let times: [Double]
  let slice: Double

  init(_ song: Song, start: Double, beats: Double, sliceBeats: Double?) throws {
    slice = sliceBeats ?? beats
    guard (0...86400).contains(start), (0.25...32).contains(beats), (0.25...beats).contains(slice),
          beats*4 == (beats*4).rounded(), slice*4 == (slice*4).rounded(),
          beats/slice == (beats/slice).rounded(), beats/slice <= 16 else {
      throw PlayerIssue("Use 0.25–32 beats in quarter-beat steps. Divide into at most 16 equal slices.")
    }
    let count = Int(beats/slice)
    let width = slice
    let grid = BeatAnalysis.grid(for:song)
    if !grid.isEmpty {
      guard let first = grid.indices.min(by:{ abs(grid[$0].time-start) < abs(grid[$1].time-start) }),
            abs(grid[first].time-start) <= 30/grid[first].bpm+0.001,
            grid.count-first > Int(ceil(beats)) else {
        throw PlayerIssue("Choose a start near a stored beat with enough grid remaining, or use seconds for an exact cut.")
      }
      timing = "nearest beat"
      times = (0...count).map { i in
        let offset = Double(i)*width
        let j = first+Int(offset), fraction = offset-offset.rounded(.down)
        if fraction == 0 { return grid[j].time }
        return grid[j].time+fraction*(grid[j+1].time-grid[j].time)
      }
    } else {
      guard let tempo = song.bpm, (40...300).contains(tempo) else {
        throw PlayerIssue("No beat grid or usable tempo. Supply seconds instead.")
      }
      timing = "estimated from BPM at exact cue"
      times = (0...count).map { start + Double($0)*width*60/tempo }
    }
    guard let a = times.first, let b = times.last, a >= 0, b-a <= 16,
          zip(times,times.dropFirst()).allSatisfy({ (0.02...8).contains($1-$0) }) else {
      throw PlayerIssue("Allow up to 8 seconds per pad and 16 seconds total. Use fewer beats or shorter slices.")
    }
    guard song.mixIntent.permitsSample(from:a,to:b) else {
      throw PlayerIssue("The resolved beat range conflicts with protected music or cue limits. Choose another crop.")
    }
  }

  struct Batch {
    let cuts: [RadioSample]
    let numbers: [Int]
    let silent: [Int]
  }

  func read(_ song: Song, name: String, stem: String?, set: String?) throws -> Batch {
    let label = name.trimmingCharacters(in:.whitespacesAndNewlines)
    guard (1...40).contains(label.count), !label.contains(where:\.isNewline) else {
      throw PlayerIssue("Use a one-line sample name of 1–40 characters.")
    }
    var result = [RadioSample](), numbers = [Int](), silent = [Int]()
    let input = try RadioSample.Input(song,stem:stem,set:set)
    try input.spec?.check(times[0],times[times.count-1])
    for i in 1..<times.count {
      let suffix = times.count == 2 ? "" : " \(i)"
      let start = times[i-1]
      let pad = try RadioSample.read(input,name:String(label.prefix(40-suffix.count))+suffix,
        start:start,seconds:times[i]-start,allowSilence:true,sourceBeats:slice)
      if pad.peak <= 0.00001 { silent.append(i); continue }
      result.append(pad)
      numbers.append(i)
    }
    guard !result.isEmpty else { throw PlayerIssue("No audible slices in the chosen range.") }
    return Batch(cuts:result,numbers:numbers,silent:silent)
  }
}

extension PassageStudio {
  func beatCuts(_ song: Song, name: String, start: Double, beats: Double, slice: Double?,
                stem: String?, set: String?) async throws -> String {
    let (plan,group,isolation) = try await Self.prepare {
      let plan = try BeatCuts(song,start:start,beats:beats,sliceBeats:slice)
      let group = try plan.read(song,name:name,stem:stem,set:set)
      var isolation: Object?
      if stem != nil, slice == nil, let pad = group.cuts.first,
         let original = try? RadioSample.read(song,name:name,stem:nil,start:pad.cut.start_seconds,
                                             seconds:pad.cut.seconds,sourceBeats:beats) {
        isolation = pad.isolationReport(against:original)
      }
      return (plan,group,isolation)
    }
    try Task.checkCancellation()
    var cuts = group.cuts.map(\.cut)
    if slice != nil {
      // The same edit must give the DJ the same handle and pad keys on
      // retry. Include silent positions and the exact source version.
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      var identity = try encoder.encode(plan.times)
      identity.append(try encoder.encode(group.numbers))
      identity.append(try encoder.encode(name))
      var first = cuts[0]
      first.key = ""
      identity.append(try encoder.encode(first))
      let set = "slices-" + SHA256.hash(data:identity).prefix(10).map { String(format:"%02x",$0) }.joined()
      for i in cuts.indices { cuts[i].slice = .init(set:set,number:group.numbers[i]) }
    }
    let saved = bank.storeSlices(cuts)
    var rows = [Object]()
    for i in group.cuts.indices {
      var pad = group.cuts[i]
      pad.cut = saved[i]
      pads[pad.cut.key] = pad
      rows.append(["slice":group.numbers[i],"key":pad.cut.key,"start_seconds":pad.cut.start_seconds,
                   "seconds":pad.cut.seconds,"peak":RegionMap.rounded(Double(pad.peak))])
    }
    var report: Object = ["timing":plan.timing,"id":song.id,"requested_start_seconds":start,
      "start_seconds":plan.times[0],"end_seconds":plan.times[plan.times.count-1],"source_beats":beats]
    report["source_bpm"] = song.bpm
    report["source_key"] = song.key.nonempty
    report["stem"] = stem
    report["stem_set"] = saved[0].stem_set
    if slice == nil {
      report.merge(saved[0].info,uniquingKeysWith:{ _,value in value })
      report["levels"] = group.cuts[0].levelReport
      report["isolation"] = isolation
    } else {
      report["slice_set"] = saved[0].slice?.set
      report["slice_beats"] = plan.slice
      report["slices"] = rows
      if !group.silent.isEmpty { report["skipped_silent_slices"] = group.silent }
    }
    return try Director.json(report)
  }
}
