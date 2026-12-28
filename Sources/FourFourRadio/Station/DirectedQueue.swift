import Foundation

/// Reconcile a cloud decision with what is actually playing when it arrives.
/// The renderer still has the final word if it has advanced beyond the display.
struct DirectedQueue {
  let songs: [Song]
  let immediate: Bool
  let opensFromPause: Bool
  let replace: Bool
  let replacement: Song?

  init(_ choices: [Song], action: QueueAction, immediate requested: Bool,
       origin: UUID?, state: OutputState, paused: Bool, unavailable: Set<String>,
       requestedFromPause: Bool = false) {
    let head = state.head
    let samePlay = requested && !paused && head.playID == origin
    opensFromPause = samePlay && requestedFromPause && !state.playing && origin != nil
    immediate = requestedFromPause ? opensFromPause : samePlay && head.mix.isEmpty
    replace = immediate || action == .replace
    var blocked = unavailable
    if let current = head.song { blocked.insert(current.id) }
    if !opensFromPause, !head.mix.isEmpty, let incoming = head.incoming { blocked.insert(incoming.id) }
    if !replace { blocked.formUnion(state.upcoming.map(\.id)) }
    songs = choices.filter { blocked.insert($0.id).inserted }
    if opensFromPause {
      // A queued deck can already be partway through a frozen overlap.
      // Open a fresh copy before changing any state on the producer.
      replacement = songs.first
    } else if replace, let next = state.upcoming.first, next.id != songs.first?.id {
      replacement = songs.first
    } else {
      replacement = nil
    }
  }
}
