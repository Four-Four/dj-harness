import Foundation

extension LibraryExploration {
  struct Review: Codable, Equatable, Sendable {
    let model: String?
    let date: Date?
    let nextAnalysis: String?
    let summary: String?

    static func display(in memory: MusicMemory) throws -> Self? {
      if let review = try memory.analysisReview() { return review }
      // Older runs saved a technical handover, with no model or timestamp.
      guard let handover = try memory.guidance()?.analysis else { return nil }
      return Self(model: nil, date: nil, nextAnalysis: nil, summary: handover)
    }
  }
}

extension LibraryExploration.Session {
  // Count distinct eligible recordings. A named pairing is evidence of an
  // available route, not evidence that the model heard either recording.
  func coverage() throws -> Object {
    var outgoing = [String: Set<String>]()
    var incoming = Set<String>()
    var annotated = Set<String>()
    func eligible(_ id: String) -> Bool { library.byID[id] != nil && library.material[id] == nil }
    for note in try memory.attachedNotes() {
      if note.isPairing {
        let a = note.trackIDs[0], b = note.trackIDs[1]
        guard a != b, eligible(a), eligible(b) else { continue }
        outgoing[a, default: []].insert(b)
        incoming.insert(b)
      } else {
        annotated.formUnion(note.trackIDs.filter(eligible))
      }
    }
    struct Counts {
      var total = 0, notes = 0, paired = 0, exits = 0, alternatives = 0, clips = 0
      mutating func count(hasNote: Bool, successors n: Int, hasPredecessor: Bool, clip: Bool) {
        total += 1
        if hasNote { notes += 1 }
        if n > 0 || hasPredecessor { paired += 1 }
        if n > 0 { exits += 1 }
        if n > 1 { alternatives += 1 }
        if clip { clips += 1 }
      }
      var row: [Int] { [total, notes, paired, exits, alternatives, clips] }
    }
    var total = Counts(), genres = [String: Counts]()
    for song in library.songs where eligible(song.id) {
      func include(_ counts: inout Counts) {
        counts.count(hasNote: annotated.contains(song.id), successors: outgoing[song.id]?.count ?? 0,
                     hasPredecessor: incoming.contains(song.id), clip: receivedClipIDs.contains(song.id))
      }
      include(&total)
      include(&genres[song.genre.nonempty ?? "(untagged)", default: Counts()])
    }
    let ranked = genres.keys.sorted {
      let a = genres[$0]!, b = genres[$1]!
      return a.total == b.total ? $0 < $1 : a.total > b.total
    }
    let featured = Set(ranked.prefix(12)).union(ranked.filter { genres[$0]!.clips > 0 }.prefix(12))
    return [
      "basis": "Distinct recordings. Notes and pairings are cumulative, including cross-genre links. Listed or annotated does not mean heard. Clip counts cover only successful replies this run before this request.",
      "columns": ["eligible", "with_recording_note", "in_any_pair", "with_successor",
                  "with_multiple_successors", "clip_received_this_run"],
      "library": total.row,
      "selected_exact_genres": Dictionary(uniqueKeysWithValues: featured.map { ($0, genres[$0]!.row) }),
      "clip_seconds_requested": activity.seconds, "clip_seconds_limit": activity.clipAllowance
    ]
  }
}
