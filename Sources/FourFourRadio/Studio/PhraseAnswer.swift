// SPDX-License-Identifier: MIT
import Foundation

/// Plan openings before rehearsal. A level follower cannot know if the next
/// syllable is 50 ms away or two bars away. Measure the source at its cue.
struct PhraseAnswer: Codable, Equatable, Sendable {
  let source: Int
  var min_beats, fade_beats: Double?
  var threshold_db, floor: Float?
  var stem_set: String?

  static var schema: Object {
    func range(_ lo: Double, _ hi: Double) -> Object { ["type":"number","minimum":lo,"maximum":hi] }
    return ["type":"object","required":["source"],"additionalProperties":false,
      "description":"Let a non-lead layer through in gaps in a covering deck's isolated stem, or its cached vocals for a full record. Defaults 1 beat minimum, 0.125 beat fades, −38 dBFS, floor 0.",
      "properties":["source":["type":"integer","minimum":1,"maximum":4] as Object,"min_beats":range(0.25,32),
        "fade_beats":range(0.015625,2),"threshold_db":range(-60,-12),"floor":TransitionFX.unit,
        "stem_set":["type":"string"]] as Object]
  }

  struct Map: Sendable {
    let gaps: [Range<Int>]
    let fade: Int
    let bed: Float
    let scale: Double
    func gain(_ frame: Int, index: inout Int) -> Float {
      while index < gaps.count && frame >= gaps[index].upperBound { index += 1 }
      guard index < gaps.count, gaps[index].contains(frame) else { return bed }
      let gap = gaps[index]
      let n = min(frame-gap.lowerBound,gap.upperBound-1-frame)
      let t = min(1,Float(n)/Float(fade))
      return bed+(1-bed)*t*t*(3-2*t)
    }
    var summary: Object {
      ["count":gaps.count,"first_gaps_beats":gaps.prefix(8).map {
        [Double($0.lowerBound)/scale,Double($0.upperBound)/scale].map { ($0*100).rounded()/100 }
      }]
    }
  }

  static func prepare(_ clips: inout [DeckPassage.Clip], draft: inout PassageDraft, beat: Double,
                      stems: (URL)->[String:URL]) throws {
    var levels = [String:[Float]]()
    for i in clips.indices {
      let target = clips[i].part
      guard var spec = target.answer else { continue }
      guard target.lead_beat == nil, target.deck != spec.source, (1...4).contains(spec.source),
            (0.25...32).contains(spec.min_beats ?? 1), (1.0/64...2).contains(spec.fade_beats ?? 0.125),
            (-60 ... -12).contains(spec.threshold_db ?? -38), (0...1).contains(spec.floor ?? 0),
            let j = clips.firstIndex(where:{ $0.part.deck == spec.source &&
              $0.part.start <= target.start && $0.part.end >= target.end }) else {
        throw PlayerIssue("Use answer on a layer covered by one other record part. Check floor, threshold_db and gap lengths.")
      }
      let key = clips[j], p = key.part
      let span = p.loop_beats ?? p.end-p.start
      guard span <= 128 else { throw PlayerIssue("Use a call of up to 128 beats or a shorter loop.") }
      let set = p.stem_set ?? StemSet.best(key.song.url)?.spec.key ?? "original"
      if let pinned = spec.stem_set, pinned != set && p.stem_set != nil {
        throw PlayerIssue("Answer and call must use the same stem version.")
      }
      spec.stem_set = spec.stem_set ?? set
      let steps = span*64
      let cacheKey = String(j) + "_" + (spec.stem_set ?? "original")
      if levels[cacheKey] == nil {
        let input = try RadioSample.Input(key.song,stem:p.stem ?? "vocals",set:spec.stem_set,stems:stems)
        clips[j].answerHold = input.hold
        let duration = Double(span)*beat*key.rate
        var measured = [Float]()
        let chunks = max(1,Int(ceil(duration/7.9)))
        for k in 0..<chunks {
          try Task.checkCancellation()
          let a = steps*k/chunks, b = steps*(k+1)/chunks
          let unit = duration/Double(steps)
          let sample = try RadioSample.read(input,name:"Call",start:key.cue+Double(a)*unit,seconds:Double(b-a)*unit,
                                            saved:nil,allowSilence:true,sourceBeats:nil)
          for m in 0..<(b-a) {
            let lo = m*sample.frames.count/(b-a), hi = (m+1)*sample.frames.count/(b-a)
            var energy: Float = 0
            for f in sample.frames[lo..<hi] { energy += f.x*f.x+f.y*f.y }
            measured.append(sqrt(energy/Float(max(1,2*(hi-lo)))))
          }
        }
        levels[cacheKey] = measured
      }
      guard let values = levels[cacheKey] else { throw PlayerIssue("Missing call signal.") }
      let map = try spec.windows(values,sourceStart:p.start,from:target.start,to:target.end,beat:beat)
      draft.parts[i].answer = spec
      clips[i].part.answer = spec
      clips[i].openings = map
    }
  }

  func windows(_ values: [Float], sourceStart: Int, from: Int, to: Int, beat: Double) throws -> Map {
    let threshold = pow(10,(threshold_db ?? -38)/20)
    let scale = MixDeck.hz*beat
    guard values.contains(where:{ $0 >= threshold }) else {
      throw PlayerIssue("No call rises above the threshold. Check the source, level or stem.")
    }
    let minimum = Int(ceil((min_beats ?? 1)*64))
    let fade = Int(((fade_beats ?? 0.125)*scale).rounded())
    var gaps = [Range<Int>](), start: Int?
    for n in (from*64)...(to*64) {
      if n < to*64 && values[(n-sourceStart*64)%values.count] < threshold {
        if start == nil { start = n }
      } else if let a = start {
        let lo = Int((Double(a)*scale/64).rounded()), hi = Int((Double(n)*scale/64).rounded())
        if n-a >= minimum && hi-lo >= 2*fade { gaps.append(lo..<hi) }
        start = nil
      }
    }
    guard !gaps.isEmpty else { throw PlayerIssue("No call gaps fit the answer. Check the cue, threshold and minimum length.") }
    return Map(gaps:gaps,fade:fade,bed:floor ?? 0,scale:scale)
  }
}
