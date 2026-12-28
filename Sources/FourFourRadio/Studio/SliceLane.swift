// SPDX-License-Identifier: MIT
import Foundation

/// Expand a numbered edit only during preparation. The score retains the
/// original numbers, so changing tempo or editing the order starts from source.
struct SliceLane {
  typealias Cut = RadioSampleBank.Cut
  typealias Lane = DrumLoop.Lane
  typealias Hit = SamplePattern.Hit

  struct Part {
    let lane: Lane
    let cut: Cut?
  }
  struct Marker: Sendable {
    let frame: Int
    let number: Int
  }
  let parts: [Part]
  let markers: [Marker]

  static func selected(_ lane: Lane, from sources: [Cut]) throws -> [Int:Cut] {
    guard let order = lane.order, (1...64).contains(order.count),
          order.allSatisfy({ (-16...16).contains($0) }), order.contains(where:{ $0 != 0 }),
          lane.hits == nil, lane.grid == nil, lane.root == nil, lane.repeat_beats == nil else {
      throw PlayerIssue("Give a slice_set as sound and 1–64 slice numbers as order. Use 0 for a rest and negative numbers for reverse. Omit grid, hits, root and repeat_beats.")
    }
    var result = [Int:Cut]()
    // On an edit prefer the frozen copies inside the old score. An unused
    // or skipped slice must never be loaded to play its neighbours.
    for number in Set(order.map(abs)).sorted() where number != 0 {
      guard let cut = sources.first(where:{ $0.slice?.set == lane.sound && $0.slice?.number == number }),
            cut.masterIDs == nil, !cut.isInstrument, let width = cut.sourceBeats,
            (0.25...32).contains(width), (0.02...8).contains(cut.seconds) else {
        throw PlayerIssue("Slice \(number) is unavailable. Use the returned slice_set and slice numbers. Put 0 in silent positions or recut the phrase.")
      }
      result[number] = cut
    }
    return result
  }

  init(_ lane: Lane, from sources: [Cut], beats: Int, bpm: Double, swing: Double) throws {
    let cuts = try Self.selected(lane,from:sources)
    guard let order = lane.order, let width = cuts.values.first?.sourceBeats,
          cuts.values.allSatisfy({ $0.sourceBeats == width }) else {
      throw PlayerIssue("Choose slices from one set.")
    }
    let step = lane.step_beats ?? width
    let span = Double(order.count)*step
    guard (0.125...16).contains(step), (0.25...Double(beats)).contains(span) else {
      throw PlayerIssue("The slice order must fit within the pattern. Use more beats or a shorter step_beats.")
    }
    let clock = SamplePattern(key:lane.sound,swing:swing)
    func onset(_ i: Int) -> Double {
      i == order.count ? span : clock.time(Hit(beat:Double(i)*step))
    }
    let fit = lane.fit ?? true
    var groups = [String:[Hit]](), sounds = [String:Cut]()
    var i = 0
    while i < order.count {
      let number = order[i]
      guard var cut = cuts[abs(number)] else { i += 1; continue }
      let reverse = number < 0
      var end = i+1
      // Render adjacent cells as a single take. This keeps held notes
      // continuous. Keep separate attacks where local timing changes.
      if fit && swing == 0 && lane.choke == nil {
        while end < order.count, order[end] == order[end-1]+1,
              let next = cuts[abs(order[end])], let joined = Self.join(cut,next,reverse:reverse) {
          cut = joined
          end += 1
        }
      }
      let duration = onset(end)-onset(i)
      if fit {
        let ratio = duration*60/bpm/cut.seconds
        guard (0.4999...2.0001).contains(ratio) else {
          let percent = String(format:"%.1f",ratio*100)
          throw PlayerIssue("Lane \(lane.name), slice \(abs(number)) at \(bpm) BPM needs \(percent)% of its original duration. Fit allows 50–200%. Change step_beats or use fit:false to play at native speed until the next step.")
        }
      }
      let hit = Hit(beat:Double(i)*step,reverse:reverse,gate:duration,duration_beats:fit ? duration : nil)
      groups[cut.key,default:[]].append(hit)
      sounds[cut.key] = cut
      i = end
    }
    parts = try sounds.keys.sorted().map { key in
      let part = Lane(name:lane.name,sound:key,repeat_beats:span,hits:groups[key],
                      gain:lane.gain,pan:lane.pan,choke:lane.choke)
      _ = try part.pattern(beats:beats,swing:swing)
      return Part(lane:part,cut:sounds[key])
    }
    var cues = [Marker]()
    let frames = 60/bpm*MixDeck.hz
    for cycle in 0..<Int(ceil(Double(beats)/span)) {
      for j in order.indices {
        let beat = Double(cycle)*span+onset(j)
        if beat >= Double(beats) { break }
        cues.append(Marker(frame:Int((beat*frames).rounded()),number:order[j]))
      }
    }
    markers = cues
  }

  private static func join(_ a: Cut, _ b: Cut, reverse: Bool) -> Cut? {
    let (left,right) = reverse ? (b,a) : (a,b)
    guard let w = left.sourceBeats, let v = right.sourceBeats,
          left.id == right.id, left.stem == right.stem, left.stem_set == right.stem_set,
          left.size == right.size, left.modified == right.modified,
          abs(left.start_seconds+left.seconds-right.start_seconds) < 0.0000001,
          // Rekordbox stores timestamps in whole milliseconds. At 128
          // BPM a steady 468.75 ms beat alternates between 468 and 469.
          // Include that full tick plus floating point rounding error.
          abs(left.seconds/w-right.seconds/v) <= 0.0010001 else { return nil }
    let duration = right.start_seconds+right.seconds-left.start_seconds
    guard duration <= 8 else { return nil }
    return Cut(key:left.key+"+"+right.key,name:left.name,id:left.id,stem:left.stem,
      start_seconds:left.start_seconds,seconds:duration,modified:left.modified,size:left.size,
      title:left.title,artist:left.artist,stem_set:left.stem_set,sourceBeats:w+v)
  }
}

extension DrumLoop {
  /// Freeze only the referenced pads. A recalled score can play even if
  /// the original slice set is no longer in the session bank.
  mutating func bindSources(saved: [Cut], lookup: (String) -> Cut?) throws {
    var used = [String:Cut]()
    for lane in lanes {
      if lane.order != nil {
        for source in try SliceLane.selected(lane,from:sources+saved).values { used[source.key] = source }
      } else if DrumPatch.Voice(rawValue:lane.sound) == nil {
        guard let source = sources.first(where:{ $0.key == lane.sound }) ?? lookup(lane.sound),
              source.loop == nil, source.masterIDs == nil else {
          throw PlayerIssue("Use a voice, library cut, patch, or slice_set with order for \(lane.sound.prefix(40)). Place master cuts and other patterns on separate pads.")
        }
        used[source.key] = source
      }
    }
    sources = used.values.sorted { $0.key < $1.key }
  }
}
