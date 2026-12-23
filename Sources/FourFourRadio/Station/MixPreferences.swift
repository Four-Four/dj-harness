import Combine
import Foundation

/// The DJ can suggest wording. Only the listener can change the saved default.
@MainActor final class MixPreferences: ObservableObject {
  nonisolated static let limit = 600
  private let defaults: UserDefaults
  private static let guidanceKey = "listenerMixPreferences"
  private static let questionsKey = "askAboutTransitions"
  @Published private(set) var guidance: String
  @Published var ask: Bool {
    didSet { defaults.set(ask, forKey: Self.questionsKey) }
  }
  @Published private(set) var suggestion: String?

  init(_ defaults: UserDefaults) {
    self.defaults = defaults
    guidance = defaults.string(forKey: Self.guidanceKey) ?? ""
    ask = defaults.object(forKey: Self.questionsKey) as? Bool ?? true
  }

  func edit(_ text: String) {
    suggestion = nil
    guidance = String(text.prefix(Self.limit))
    defaults.set(guidance, forKey: Self.guidanceKey)
  }

  func suggest(_ text: String?, basedOn snapshot: String) {
    guard let text, guidance == snapshot, !text.isEmpty, text.count <= Self.limit,
          text != guidance else { return }
    suggestion = text
  }

  func saveSuggestion() {
    if let suggestion { edit(suggestion) }
  }

  func dismiss() { suggestion = nil }
}

/// Count completed audible handovers, never scheduled cues or deck loads.
/// The next regular DJ call carries the question. No additional model calls.
struct MixFeedback {
  private var completed = 0
  private var next = 1
  private(set) var waitingForAnswer = false
  private var latest: [String:String]?

  mutating func observe(from prior: Playhead, to head: Playhead) {
    guard head.playID != prior.playID else { return }
    latest = nil
    guard prior.playID != nil, head.playID != nil, !prior.mix.isEmpty,
          let outgoing = prior.song, let incoming = head.song,
          incoming.id == prior.incoming?.id else { return }
    completed += 1
    latest = ["from": outgoing.title, "to": incoming.title, "style": prior.mix,
              "outgoing_finished_at": radioTime(prior.position),
              "outgoing_duration": radioTime(prior.duration)]
  }

  func due(_ state: OutputState) -> [String:String]? {
    guard state.playing, state.head.mix.isEmpty, state.immediateTarget == nil,
          !waitingForAnswer, completed >= next else { return nil }
    return latest
  }

  mutating func asked() {
    waitingForAnswer = true
    next = completed + 4
  }

  mutating func listenerSpoke() { waitingForAnswer = false }
}
