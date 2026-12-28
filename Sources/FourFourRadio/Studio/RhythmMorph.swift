// SPDX-License-Identifier: MIT
import Foundation

extension DrumLoop {
  struct Morph: Codable, Sendable, Equatable {
    let from, to: String
    let cycles: Int
  }

  // Compile switches into ordinary cycle-limited events. Match the two
  // versions of a hit by lane and sixteenth, keeping each actual onset.
  func morphing(from: String, into target: Self, named to: String, cycles: Int, tempo: Double) throws -> Self {
    guard morph == nil, target.morph == nil, beats == target.beats, (3...32).contains(cycles),
          (1...16).contains(beats), beats*cycles <= 64, lanes.count+target.lanes.count <= 12,
          (40...300).contains(tempo), Double(beats*cycles)*60/tempo <= 40 else {
      throw PlayerIssue("Morph two equal-length patterns with up to 12 total lanes, over 3–32 cycles, up to 64 beats and 40 seconds.")
    }
    struct Position: Hashable {
      let lane: String
      let cell: Int
    }
    func position(_ lane: Lane, _ hit: SamplePattern.Hit) -> Position {
      Position(lane:lane.name,cell:Int((hit.beat*4).rounded()) % (beats*4))
    }
    func expand(_ loop: Self) throws -> [Lane] {
      try loop.lanes.map { lane in
        let pattern = try lane.pattern(beats:beats,swing:loop.swing)
        let length = pattern.repeat_beats ?? Double(beats)
        var hits = [SamplePattern.Hit]()
        for cycle in 0..<Int(ceil(Double(beats)/length)) {
          for hit in pattern.steps where hit.plays(cycle) {
            let time = Double(cycle)*length + pattern.time(hit)
            if time >= Double(beats) { continue }
            guard hits.count < 64 else { throw PlayerIssue("Use at most 64 hits per lane in each source cycle.") }
            var h = hit
            h.beat = time
            hits.append(h)
          }
        }
        var compiled = lane
        compiled.hits = hits
        compiled.grid = nil
        compiled.step_beats = nil
        compiled.repeat_beats = Double(beats)
        return compiled
      }
    }
    let old = try expand(self), new = try expand(target)
    let slots = Set((old+new).flatMap { lane in (lane.hits ?? []).map { position(lane,$0) } })
    // Change less prominent subdivisions before the main pulses.
    let order = slots.sorted { a,b in
      func priority(_ cell: Int) -> Int { cell%2 == 1 ? 0 : cell%4 == 2 ? 1 : 2 }
      return (priority(a.cell),a.lane,a.cell) < (priority(b.cell),b.lane,b.cell)
    }
    var change = [Position:Int]()
    for (i,slot) in order.enumerated() {
      change[slot] = 1 + i*(cycles-2)/max(1,order.count-1)
    }
    func schedule(_ group: [Lane], incoming: Bool) throws -> [Lane] {
      try group.enumerated().map { n,lane in
        var row = lane
        row.name = (incoming ? "B" : "A")+String(n+1)+" "+String(lane.name.prefix(20))
        row.hits = try (lane.hits ?? []).map { hit in
          guard let turn = change[position(lane,hit)] else { throw PlayerIssue("Missing morph position.") }
          var copy = hit
          copy.from_cycle = incoming ? turn : nil
          copy.until_cycle = incoming ? nil : turn
          return copy
        }
        return row
      }
    }
    var sounds = sources
    for sound in target.sources {
      if let other = sounds.first(where:{ $0.key == sound.key }) {
        guard sound == other else { throw PlayerIssue("Conflicting sound versions. Rebuild one pattern.") }
      } else { sounds.append(sound) }
    }
    let changes = try schedule(old,incoming:false)+schedule(new,incoming:true)
    return Self(beats:beats*cycles,bpm:tempo,swing:0,lanes:changes,sources:sounds,
                morph:Morph(from:from,to:to,cycles:cycles))
  }
}
