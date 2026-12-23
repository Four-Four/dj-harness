import AVFoundation
import Combine
import Speech

enum PromptSpeechEvent {
  case transcript(String, final: Bool)
  case failure(String)
}

@MainActor protocol PromptSpeechInput: AnyObject {
  func start(_ update: @escaping @MainActor (PromptSpeechEvent) -> Void) async throws
  func stop()
  func cancel()
}

@MainActor final class PromptDictation: ObservableObject {
  enum Phase { case idle, starting, listening, finishing }
  @Published private(set) var draft = ""
  @Published private(set) var phase = Phase.idle
  @Published private(set) var message: String?
  private let makeInput: @MainActor () -> PromptSpeechInput
  private var input: PromptSpeechInput?
  private var sessionID: UUID?
  private var prefix = ""
  private var heardSpeech = false
  private var operation: Task<Void, Never>?
  private var timeout: Task<Void, Never>?

  init(makeInput: @escaping @MainActor () -> PromptSpeechInput = { MacPromptSpeechInput() }) {
    self.makeInput = makeInput
  }

  func edit(_ text: String) {
    cancel()
    draft = text
    message = nil
  }

  func toggle() {
    switch phase {
    case .idle: start()
    case .starting: cancel()
    case .listening: stop()
    case .finishing: break
    }
  }

  func discard() {
    guard phase != .idle else { return }
    cancel()
    draft = prefix
    message = nil
  }

  func cancel() {
    sessionID = nil
    operation?.cancel()
    operation = nil
    timeout?.cancel()
    timeout = nil
    input?.cancel()
    input = nil
    phase = .idle
  }

  private func start() {
    let id = UUID()
    let input = makeInput()
    self.input = input
    sessionID = id
    prefix = draft
    heardSpeech = false
    message = nil
    phase = .starting
    operation = Task {
      do {
        try await input.start { [weak self] event in
          guard let self, sessionID == id else { return }
          switch event {
          case let .transcript(words, final):
            let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
              heardSpeech = true
              let separator = prefix.last.map { $0.isWhitespace ? "" : " " } ?? ""
              draft = prefix + separator + text
            }
            if final { finishTranscript() }
          case let .failure(reason):
            cancel()
            message = reason
          }
        }
        guard sessionID == id else { return }
        phase = .listening
        timeout = Task {
          try? await Task.sleep(for: .seconds(60))
          if !Task.isCancelled, sessionID == id { stop() }
        }
      } catch {
        guard sessionID == id else { return }
        cancel()
        message = error.localizedDescription
      }
    }
  }

  private func stop() {
    phase = .finishing
    timeout?.cancel()
    let id = sessionID
    input?.stop()
    // Keep the last partial transcript if the service never returns a final one.
    timeout = Task {
      try? await Task.sleep(for: .seconds(3))
      guard !Task.isCancelled, sessionID == id else { return }
      finishTranscript()
    }
  }

  private func finishTranscript() {
    cancel()
    if !heardSpeech { message = "No speech detected. Click the microphone to try again." }
  }
}

@MainActor private final class MacPromptSpeechInput: PromptSpeechInput {
  private var mic: PromptMicrophone?
  private var recognizer: SFSpeechRecognizer?
  private var recognition: SFSpeechRecognitionTask?

  func start(_ update: @escaping @MainActor (PromptSpeechEvent) -> Void) async throws {
    try Task.checkCancellation()
    let authorization = await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
    }
    try Task.checkCancellation()
    guard authorization == .authorized else {
      throw PlayerIssue("Allow \(RadioIdentity.title) in System Settings → Privacy & Security → Speech Recognition.")
    }
    guard let service = SFSpeechRecognizer(), service.supportsOnDeviceRecognition else {
      throw PlayerIssue("On-device speech recognition is unavailable for the current language. Check System Settings → Keyboard → Dictation.")
    }
    guard service.isAvailable else { throw PlayerIssue("Speech recognition is unavailable. Try again in a moment.") }
    let allowed = await AVCaptureDevice.requestAccess(for: .audio)
    try Task.checkCancellation()
    guard allowed else {
      throw PlayerIssue("Allow \(RadioIdentity.title) in System Settings → Privacy & Security → Microphone.")
    }

    recognizer = service
    service.queue = .main
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.requiresOnDeviceRecognition = true
    request.shouldReportPartialResults = true
    request.taskHint = .dictation
    request.addsPunctuation = true
    recognition = service.recognitionTask(with: request) { result, error in
      let words = result?.bestTranscription.formattedString
      let final = result?.isFinal == true
      let message = error?.localizedDescription
      DispatchQueue.main.async {
        if let words { update(.transcript(words, final: final)) }
        if let message, !final { update(.failure(message)) }
      }
    }
    let capture = PromptMicrophone(request: request)
    mic = capture
    try await capture.start { message in
      DispatchQueue.main.async { update(.failure(message)) }
    }
  }

  func stop() { mic?.stop() }

  func cancel() {
    mic?.stop()
    mic = nil
    recognition?.cancel()
    recognition = nil
    recognizer = nil
  }
}

/// Capture only the default Mac input. The music engine and its selected output
/// keep running. Serialize sample delivery and endAudio on the same queue.
private final class PromptMicrophone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
  private let queue = DispatchQueue(label: "radio.prompt.microphone")
  private let capture = AVCaptureSession()
  private let request: SFSpeechAudioBufferRecognitionRequest
  private var errorObserver: NSObjectProtocol?
  private var stopped = false

  init(request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }

  func start(failed: @escaping @Sendable (String) -> Void) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      queue.async { [self] in
        do {
          guard !stopped else { throw CancellationError() }
          guard let device = AVCaptureDevice.default(for: .audio) else {
            throw PlayerIssue("No microphone is available. Select an input in System Settings → Sound.")
          }
          let input = try AVCaptureDeviceInput(device: device)
          let output = AVCaptureAudioDataOutput()
          output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
                                  AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                  AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
          guard capture.canAddInput(input) else { throw PlayerIssue("Could not open the selected microphone.") }
          capture.addInput(input)
          guard capture.canAddOutput(output) else { throw PlayerIssue("Could not start microphone capture.") }
          capture.addOutput(output)
          output.setSampleBufferDelegate(self, queue: queue)
          errorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: capture, queue: nil
          ) { note in
            failed((note.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription
                   ?? "Microphone capture was interrupted.")
          }
          capture.startRunning()
          guard capture.isRunning else { throw PlayerIssue("The microphone could not start. Check the selected input in System Settings → Sound.") }
          continuation.resume()
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                     from connection: AVCaptureConnection) {
    if !stopped { request.appendAudioSampleBuffer(sampleBuffer) }
  }

  func stop() {
    queue.async { [self] in
      guard !stopped else { return }
      stopped = true
      if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
      errorObserver = nil
      if capture.isRunning { capture.stopRunning() }
      request.endAudio()
    }
  }
}
