import Testing

@testable import FourFourRadio

@MainActor private final class TestSpeechInput: PromptSpeechInput {
  var update: (@MainActor (PromptSpeechEvent) -> Void)?
  var stopped = false, cancelled = false
  var startError: PlayerIssue?
  func start(_ update: @escaping @MainActor (PromptSpeechEvent) -> Void) async throws {
    self.update = update
    if let startError { throw startError }
  }
  func stop() { stopped = true }
  func cancel() { cancelled = true }
}

@MainActor struct PromptDictationTests {
  private func start(_ prompt: PromptDictation) async throws {
    prompt.toggle()
    #expect(prompt.phase == .starting)
    for _ in 0..<100 where prompt.phase == .starting { await Task.yield() }
    try #require(prompt.phase == .listening)
  }

  @Test func partialsReplaceOnlyTheDictatedWordsAndStopWaitsForTheFinalWords() async throws {
    let input = TestSpeechInput()
    let prompt = PromptDictation { input }
    prompt.edit("Play")
    try await start(prompt)
    input.update?(.transcript("house", final: false))
    #expect(prompt.draft == "Play house")
    input.update?(.transcript("house from Berlin", final: false))
    #expect(prompt.draft == "Play house from Berlin")
    prompt.toggle()
    #expect(input.stopped && prompt.phase == .finishing)
    input.update?(.transcript("house from Berlin tonight", final: true))
    #expect(prompt.phase == .idle && input.cancelled)
    #expect(prompt.draft == "Play house from Berlin tonight")
  }

  @Test func editingOrLeavingTheComposerInvalidatesLateRecognition() async throws {
    var input = TestSpeechInput()
    let prompt = PromptDictation { input }
    try await start(prompt)
    let old = input
    old.update?(.transcript("techno", final: false))
    prompt.edit("dub techno")
    #expect(old.cancelled && prompt.phase == .idle)
    input = TestSpeechInput()
    try await start(prompt)
    old.update?(.transcript("stale first take", final: true))
    #expect(prompt.phase == .listening && prompt.draft == "dub techno")
    input.update?(.transcript("after midnight", final: false))
    prompt.cancel()
    input.update?(.transcript("stale second take", final: true))
    #expect(prompt.draft == "dub techno after midnight" && prompt.phase == .idle)
  }

  @Test func discardingDictationRestoresTypedDraftAndIgnoresLateResults() async throws {
    let input = TestSpeechInput()
    let prompt = PromptDictation { input }
    prompt.edit("Can we try")
    try await start(prompt)
    input.update?(.transcript("drum and bass", final: false))
    prompt.discard()
    input.update?(.transcript("drum and bass tonight", final: true))
    #expect(input.cancelled && prompt.phase == .idle)
    #expect(prompt.draft == "Can we try")
  }

  @Test func failureAndSilencePreserveTheTypedRequest() async throws {
    let input = TestSpeechInput()
    let prompt = PromptDictation { input }
    prompt.edit("Something quiet ")
    input.startError = PlayerIssue("Microphone access denied.")
    prompt.toggle()
    for _ in 0..<100 where prompt.phase == .starting { await Task.yield() }
    #expect(prompt.phase == .idle && prompt.message == "Microphone access denied.")
    input.startError = nil
    try await start(prompt)
    input.update?(.transcript("", final: true))
    #expect(prompt.phase == .idle && prompt.message?.contains("No speech") == true)
    #expect(prompt.draft == "Something quiet ")
    try await start(prompt)
    input.update?(.transcript("with vocals", final: false))
    input.update?(.failure("Microphone disconnected."))
    #expect(prompt.draft == "Something quiet with vocals" && prompt.message == "Microphone disconnected.")
  }
}
