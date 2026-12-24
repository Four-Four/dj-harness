import Foundation
import Combine

/// The position in the continuous master mix and the position in a source file
/// are different clocks. A seek moves only the latter. No paths or audio here.
struct PlayedSet: Codable, Identifiable, Sendable {
  struct Cue: Codable, Sendable {
    var frame: Int
    let deck: Int
    let title: String
    let artist: String
    let source: Double
    var playID: UUID?
    var trackID: String?
    var layer = false
    var stem: String?
    var loop: Int?
    var bpm: Double?
    var key: String?
    var mix: String?
    var seconds: Double { Double(frame) / MixDeck.hz }

    var caption: String {
      var bits: [String] = []
      if let stem { bits.append(stem) }
      if let loop { bits.append("\(loop) beat loop") }
      if !layer, let bpm, bpm.isFinite, bpm > 0 { bits.append(String(format: "%.0f bpm", bpm)) }
      if let key, !key.isEmpty { bits.append(key) }
      if let mix, !mix.isEmpty, bits.count < 3 { bits.append(mix) }
      if bits.isEmpty { bits.append("from " + PlayedSet.clock(source)) }
      return bits.joined(separator: " / ")
    }
  }
  var id = UUID()
  var date = Date()
  var frames = 0
  var cues: [Cue] = []
  var duration: Double { Double(frames) / MixDeck.hz }
  var leadCount: Int { cues.lazy.filter { !$0.layer }.count }
  static func clock(_ elapsed: Double) -> String {
    let s = Int(max(0, min(999_999_999, elapsed.rounded())))
    return (s >= 3600 ? "\(s / 3600):" : "") + String(format: "%02d:%02d", s / 60 % 60, s % 60)
  }
  var label: String {
    date.formatted(date: .abbreviated, time: .shortened) + " · " + (cues.first?.title ?? "Set")
  }
}

/// Runs only on Output's producer queue, after the device reports presentation.
/// Neither rehearsal nor decoding ahead can add a mark. Send one batch per tick.
struct SetCapture {
  struct Batch: Sendable {
    var generation: Int
    var frames = 0
    var cues: [PlayedSet.Cue] = []
  }
  private struct Part: Equatable {
    var title: String
    var artist: String
    var stem: String?
    var loop: Int?
    var sampleKey: String?
  }
  private var layers: [Int: Part] = [:]
  private var lead: UUID?
  private var next: (String, String, Int, String)?
  var generation = 0

  mutating func present(_ head: Playhead, frames: Int, into batch: inout Batch) {
    guard frames > 0, let song = head.song, let id = head.playID else { return }
    let decks = head.decks
    if lead != id {
      let arrival = next.flatMap { $0.0 == song.title && $0.1 == song.artist ? $0 : nil }
      let deck = decks?.lead ?? arrival?.2 ?? head.leadChannel
      batch.cues.append(.init(frame: batch.frames, deck: deck, title: song.title, artist: song.artist,
        source: head.position, playID: id, trackID: song.id, bpm: head.bpm ?? song.bpm, key: song.key,
        mix: arrival?.3 ?? (head.passage ? "passage" : nil)))
      lead = id
      next = nil
    }
    if head.mix.isEmpty && !head.passage { next = nil }
    if let channels = decks?.allParts {
      if let incoming = channels.first(where: { $0.active && $0.role == .incoming }) {
        next = (incoming.title, incoming.artist, incoming.id, decks?.name ?? head.mix)
      }
      var current = Set<Int>()
      for part in channels where part.role == .layer && part.active {
        let lane = part.id == 5 ? 5 + (part.padIndex ?? 0) : part.id
        current.insert(lane)
        let key = Part(title: part.title, artist: part.artist, stem: part.stem, loop: part.loop,sampleKey:part.sample?.key)
        if layers[lane] != key {
          layers[lane] = nil
          guard part.peak > 0.0001 else { continue }
          layers[lane] = key
          batch.cues.append(.init(frame: batch.frames, deck: part.id, title: part.title, artist: part.artist,
            source: part.seconds, layer: true, stem: part.stem, loop: part.loop,
            mix:part.sample.map { "sample “\($0.name)”" }))
        }
      }
      layers = layers.filter { current.contains($0.key) }
    } else {
      if !layers.isEmpty { layers.removeAll(keepingCapacity: true) }
      if !head.mix.isEmpty, let incoming = head.incoming {
        next = (incoming.title, incoming.artist, 2, head.mix)
      }
    }
    batch.frames += frames
  }
}

/// A set is independent of the 100-item song history, 72 short receipts and
/// the text window presented to the DJ. Checkpoint only the changing volume.
@MainActor final class SetArchive: ObservableObject {
  private let defaults: UserDefaults
  private static let indexKey = "radio.notebooks.v1"
  private static let currentKey = "radio.currentNotebook.v1"
  private static func key(_ id: UUID) -> String { "radio.notebook." + id.uuidString }
  private var lastSave = 0
  private(set) var generation = 0
  private var current = false
  private var resumedLead: UUID?
  private(set) var sets: [PlayedSet] = []

  init(_ defaults: UserDefaults) {
    self.defaults = defaults
    for name in defaults.stringArray(forKey: Self.indexKey) ?? [] {
      if let id = UUID(uuidString: name), let data = defaults.data(forKey: Self.key(id)),
         let set = try? JSONDecoder().decode(PlayedSet.self, from: data), !set.cues.isEmpty {
        sets.append(set)
      }
    }
    current = !sets.isEmpty && defaults.string(forKey: Self.currentKey) == sets.first?.id.uuidString
    if current { resumedLead = sets.first?.cues.last(where: { !$0.layer })?.playID }
  }

  func accept(_ batch: SetCapture.Batch) {
    guard batch.generation == generation, batch.frames > 0 else { return }
    if !current {
      guard !batch.cues.isEmpty else { return }
      objectWillChange.send()
      sets.insert(PlayedSet(), at: 0)
      if sets.count > 20 { defaults.removeObject(forKey: Self.key(sets.removeLast().id)) }
      current = true
      defaults.set(sets.map { $0.id.uuidString }, forKey: Self.indexKey)
      defaults.set(sets[0].id.uuidString, forKey: Self.currentKey)
    }
    for var cue in batch.cues {
      // Restoring a paused deck reopens the same play. A deliberate replay
      // gets a new play ID, even when artist and title are identical.
      if !cue.layer, let prior = resumedLead {
        resumedLead = nil
        if cue.playID == prior { continue }
      }
      cue.frame += sets[0].frames
      sets[0].cues.append(cue)
    }
    sets[0].frames += batch.frames
    if !batch.cues.isEmpty || sets[0].frames - lastSave >= 15 * Int(MixDeck.hz) { save() }
  }

  func save() {
    guard current, let set = sets.first, let data = try? JSONEncoder().encode(set) else { return }
    defaults.set(data, forKey: Self.key(set.id))
    lastSave = set.frames
  }

  func finish(clear: Bool = false) {
    if !clear { save() }
    objectWillChange.send()
    generation += 1
    current = false
    resumedLead = nil
    lastSave = 0
    defaults.removeObject(forKey: Self.currentKey)
    if clear {
      for set in sets { defaults.removeObject(forKey: Self.key(set.id)) }
      defaults.removeObject(forKey: Self.indexKey)
      sets.removeAll()
    }
  }
}
