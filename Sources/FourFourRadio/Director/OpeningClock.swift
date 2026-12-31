// SPDX-License-Identifier: MIT
import SwiftUI

/// Only a listener can extend a single opening. Never start an inferred track
/// from search results or a restored deck in response to a question.
@MainActor final class OpeningClock: ObservableObject {
  nonisolated static let limit = 180
  private let allowance: Int
  init(seconds: Int = OpeningClock.limit) { allowance = seconds }
  // This predicate only stops a stalled request. It never grants permission
  // to play. Playback still needs an eligible choice from the director.
  nonisolated static func requestsMusic(_ text: String) -> Bool {
    let t = text.lowercased()
    if t.range(of:#"\b(later|don't play|do not play|without playing|offline|rehearse|review|export)\b"#,options:.regularExpression) != nil { return false }
    return t.range(of:#"\b(play|spin|start|put on|mix me|give me a set|dj me)\b"#,options:.regularExpression) != nil
  }
  private var start = ContinuousClock.now
  private(set) var waiting = false
  @Published private(set) var candidate: MixDeck?
  private var deadline: (() -> Void)?
  private var serial = UUID()
  private(set) var extended = false
  private var asked = false
  private var timer: Task<Void,Never>?
  @Published private(set) var question: String?
  var remaining: Int {
    max(0, (extended ? 2 : 1)*allowance - Int(start.duration(to:.now).components.seconds))
  }
  func begin(onLimit: @escaping @MainActor () -> Void) {
    finish()
    start = .now
    waiting = true
    extended = false
    asked = false
    deadline = onLimit
    let seconds = allowance
    timer = Task { [weak self] in
      do {
        try await Task.sleep(for:.seconds(seconds))
        if self?.extended == true { try await Task.sleep(for:.seconds(seconds)) }
        guard let self, self.waiting, !Task.isCancelled else { return }
        self.expire()
      } catch {}
    }
  }
  private func expire() {
    guard waiting else { return }
    waiting = false
    let action = deadline
    deadline = nil
    action?()
    clearChoice()
  }
  func playNow() {
    guard candidate != nil else { return }
    timer?.cancel()
    expire()
  }
  func reserve(_ song: Song, reason: String?) async -> String {
    guard waiting, remaining > 0 else { return "Opening window closed." }
    let token = UUID()
    serial = token
    guard let deck = try? await Task.detached(priority:.userInitiated,operation:{ try MixDeck(song) }).value,
          waiting, remaining > 0, token == serial, !Task.isCancelled else { return "Track could not be reserved." }
    candidate = deck
    if !asked, let reason, !reason.isEmpty {
      asked = true
      question = String(DJTurn.clean(reason).prefix(200))
    }
    return "Reserved \(song.id). \(status)"
  }
  var status: String {
    "Opening deadline in \(remaining)s. " + (extended ? "Listener approved extra time." :
      question != nil ? "Awaiting permission. Keep working within the original deadline." : "No extra time approved.")
  }
  var planningUpdate: String {
    if remaining <= 30 { return status + " If asked to play, start the best available opening before the deadline." }
    if let candidate { return status + " Reserved " + candidate.song.id + " as fallback." }
    return status + " For a requested set, reserve a fallback while choosing the opening pair."
  }
  func answer(_ allow: Bool) {
    guard waiting, question != nil, remaining > 0 else { return }
    question = nil
    extended = allow
  }
  func clearChoice() { serial = UUID(); candidate = nil; question = nil }
  func finish() {
    timer?.cancel()
    timer = nil
    deadline = nil
    waiting = false
    clearChoice()
  }
}

struct OpeningPermission: View {
  @ObservedObject var clock: OpeningClock
  var body: some View {
    if let candidate = clock.candidate {
      HStack {
        Text("Ready · " + candidate.song.title).lineLimit(1).truncationMode(.tail)
        Spacer()
        Button("Play now") { clock.playNow() }
      }.font(.callout)
    }
    if let reason = clock.question {
      VStack(alignment:.leading, spacing:6) {
        Text("Can I take up to three extra minutes to prepare this set?").fontWeight(.medium)
        Text(reason).foregroundStyle(.secondary).fixedSize(horizontal:false, vertical:true)
        HStack {
          Button("Keep it under 3 minutes") { clock.answer(false) }
          Button("Allow 3 more minutes") { clock.answer(true) }
        }
      }.frame(maxWidth:.infinity,alignment:.leading).font(.callout).padding(10)
    }
  }
}
