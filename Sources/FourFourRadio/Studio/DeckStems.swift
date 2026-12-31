import Foundation

enum StemLane: String, Codable, CaseIterable, Sendable {
  case drums, bass, vocals, instruments
}

struct StemMove: Codable, Equatable, Sendable {
  var stem: StemLane
  var beat: Double
  var gain, echo, reverb: Float?

  static var schema: Object {
    let unit = TransitionFX.unit
    let item: Object = ["type":"object","additionalProperties":false,"required":["stem","beat"],
      "properties":["stem":["type":"string","enum":StemLane.allCases.map(\.rawValue)] as Object,
                    "beat":["type":"number"],"gain":unit,"echo":unit,"reverb":unit] as Object]
    return ["type":"array","maxItems":64,"items":item,
      "description":"On a deck including a lead. Requires four aligned stems. Per stem, increasing passage beats. Smooth ramps from gain 1, echo/reverb 0. For initial levels set a move at the part start. Edits replace the whole array, [] clears."]
  }

  static func validate(_ part: PassageDraft.Part) throws {
    guard let list = part.stem_moves, !list.isEmpty else { return }
    guard part.stem == nil, part.sampler == nil, list.count <= 64 else {
      throw PlayerIssue("Use up to 64 stem_moves on a deck. Omit stem and sampler.")
    }
    var last = [StemLane:Double]()
    for move in list {
      guard (Double(part.start)...Double(part.end)).contains(move.beat),
            move.beat > last[move.stem,default:-1],
            move.gain != nil || move.echo != nil || move.reverb != nil,
            [move.gain,move.echo,move.reverb].allSatisfy({ (0...1).contains($0 ?? 0) }) else {
        throw PlayerIssue("Use increasing beats per stem within the part. Supply gain, echo or reverb from 0 to 1.")
      }
      last[move.stem] = move.beat
    }
  }
}

/// The four gain lanes share the original decoder's pitch-lock splice and loop
/// seam. Common gain uses the master recording, preserving the original at unity.
/// Only differences between faders need the separated audio.
final class DeckStems {
  typealias Stereo = SIMD2<Float>
  struct Levels {
    var gains = SIMD4<Float>(repeating:1)
    var echo = SIMD4<Float>.zero
    var room = SIMD4<Float>.zero
    var label: String {
      let names = ["D","B","V","I"]
      return (0..<4).map { i in
        names[i] + String(Int((gains[i]*100).rounded())) +
          (echo[i] > 0.01 ? "E" : "") + (room[i] > 0.01 ? "R" : "")
      }.joined(separator:"  ")
    }
  }
  private final class Lane {
    let pages: StereoPages
    var loop = [Stereo]()
    var controls: PassageAutomation

    init(_ url: URL, _ clip: DeckPassage.Clip, stem: StemLane, frames: Double) throws {
      pages = try StereoPages(PCMReader(url))
      guard abs(Double(pages.length)/pages.rate-clip.duration) <= 0.05 else {
        throw PlayerIssue("The \(stem.rawValue) stem length differs from the recording. Check alignment or regenerate stems.")
      }
      try pages.loadPage(containing:Int64(clip.cue*pages.rate))
      controls = DeckStems.automation(clip.part,stem:stem,frames:frames)
    }

    func read(_ cut: TimeStretch.Splice) throws -> Stereo {
      let head = try pages.source(at:cut.head*pages.rate)
      if cut.fade == 1 { return head }
      let tail = try pages.source(at:cut.tail*pages.rate)
      return tail + (head-tail)*cut.fade
    }
  }
  private let lanes: [Lane]
  private(set) var levels = Levels()
  private(set) var delay = Stereo.zero, room = Stereo.zero

  init(_ clip: DeckPassage.Clip, frames: Double) throws {
    lanes = try StemLane.allCases.map { stem in
      guard let url = clip.stemFiles?[stem.rawValue] else { throw PlayerIssue("Missing aligned stems.") }
      return try Lane(url,clip,stem:stem,frames:frames)
    }
  }

  static func automation(_ part: PassageDraft.Part, stem: StemLane, frames: Double) -> PassageAutomation {
    var lane = part
    lane.lead_beat = 0 // Every stem starts at unity, including on layer decks.
    lane.moves = (part.stem_moves ?? []).filter { $0.stem == stem }.map {
      PassageDraft.Move(beat:$0.beat,gain:$0.gain,echo:$0.echo,reverb:$0.reverb)
    }
    return PassageAutomation(lane,frames:frames)
  }

  func beginLoop(count: Int, from cue: Double, duration: Double) {
    for lane in lanes {
      lane.pages.confineLoop(from:cue,duration:duration)
      lane.loop.reserveCapacity(count)
    }
  }

  func cacheLoopFrame(_ cut: TimeStretch.Splice) throws {
    for lane in lanes { lane.loop.append(try lane.read(cut)) }
  }

  func finishLoop() {
    for lane in lanes { LoopEdge.close(&lane.loop) }
  }

  var monitorVocal = false
  var vocal: Stereo?
  var responseLane: StemLane? { didSet { laneIndex = responseLane.flatMap { StemLane.allCases.firstIndex(of:$0) } } }
  private var laneIndex: Int?
  var responseGain: Float = 1
  func mix(_ original: Stereo, frame: Int, cut: TimeStretch.Splice, loopPosition: Double?) throws -> Stereo {
    for i in 0..<4 {
      let v = lanes[i].controls.value(at:frame)
      levels.gains[i] = v.bands.w
      levels.echo[i] = v.sends.x
      levels.room[i] = v.sends.y
    }
    delay = .zero
    room = .zero
    if let index = laneIndex {
      levels.gains[index] *= responseGain
    }
    let common = levels.gains.min()
    var dry = original*common
    for i in 0..<4 {
      let gain = levels.gains[i]
      guard (monitorVocal && i == 2) || gain != common || (gain > 0 && (levels.echo[i] > 0 || levels.room[i] > 0)) else { continue }
      let lane = lanes[i]
      let x: Stereo
      if let pos = loopPosition {
        let j = min(lane.loop.count-1,Int(pos))
        let a = lane.loop[j], b = lane.loop[j+1 == lane.loop.count ? 0 : j+1]
        x = a + (b-a)*Float(pos-Double(j))
      } else { x = try lane.read(cut) }
      if i == 2 { vocal = x }
      dry += x*(gain-common)
      delay += x*(gain*levels.echo[i])
      room += x*(gain*levels.room[i])
    }
    return dry
  }
}
