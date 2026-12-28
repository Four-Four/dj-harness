import AVFoundation
import AudioToolbox

enum OutputFailure: LocalizedError {
  case recording(OSStatus), backlog
  var errorDescription: String? {
    switch self {
    case .recording(let status): "WAV recording failed (\(status))."
    case .backlog: "The audio writer fell behind. Check the output device or disk."
    }
  }
}

/// Write only blocks that have played. A slow disk must never block the
/// producer or retain an unbounded queue.
final class BlockWriter: @unchecked Sendable {
  let queue: DispatchQueue
  private let lock = NSLock()
  private var running = false
  private var pending = 0
  private var frames = 0

  init(_ label: String) { queue = DispatchQueue(label: label, qos: .utility) }

  var written: Int { lock.withLock { frames } }
  func start() { lock.withLock { frames = 0; running = true } }
  func stop() { lock.withLock { running = false } }

  func submit(_ block: AVAudioPCMBuffer, write: @escaping (AVAudioPCMBuffer) throws -> Void,
              failed: @escaping (Error) -> Void) {
    lock.withLock {
      guard running else { return }
      if pending >= 64 {
        running = false
        queue.async { failed(OutputFailure.backlog) }
        return
      }
      pending += 1
      queue.async { [self] in
        defer { lock.withLock { pending -= 1 } }
        do {
          try write(block)
          lock.withLock { frames += Int(block.frameLength) }
        } catch {
          stop()
          failed(error)
        }
      }
    }
  }
}

package final class RadioMixRecorder: @unchecked Sendable {
  private let sink = BlockWriter("djharness.wav")
  // Only accessed on the file queue.
  private var destination: URL?
  private var file: ExtAudioFileRef?
  private var resampler: AVAudioConverter?
  private var converted: AVAudioPCMBuffer?
  private var started: (@Sendable () -> Void)?
  private var failure: (@Sendable (Error) -> Void)?
  package init() {}
  package var duration: TimeInterval { Double(sink.written) / 48_000 }

  package func start(at url: URL, rate: Double, onFirstWrite: @escaping @Sendable () -> Void,
                     onError: @escaping @Sendable (Error) -> Void) throws {
    guard rate == 48_000 else { throw OutputFailure.recording(kAudio_ParamError) }
    try sink.queue.sync {
      guard destination == nil else { throw OutputFailure.recording(kAudio_ParamError) }
      destination = url
      started = onFirstWrite
      failure = onError
      sink.start()
    }
  }

  private func check(_ status: OSStatus) throws {
    if status != noErr { throw OutputFailure.recording(status) }
  }

  private func write(_ block: AVAudioPCMBuffer) throws {
    guard let destination else { return }
    if file == nil {
      var pcm = AudioStreamBasicDescription(mSampleRate: 44_100, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
        mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
      // No erase flag. An armed recording must not overwrite a file created later.
      try check(ExtAudioFileCreateWithURL(destination as CFURL, kAudioFileWAVEType, &pcm, nil, 0, &file))
      guard let file else { throw OutputFailure.recording(kAudio_ParamError) }
      guard let format = AVAudioFormat(standardFormatWithSampleRate:44100,channels:2),
            let converter = AVAudioConverter(from:block.format,to:format) else {
        throw OutputFailure.recording(kAudio_ParamError)
      }
      try check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat,
        UInt32(MemoryLayout<AudioStreamBasicDescription>.size), format.streamDescription))
      resampler = converter
    }
    try convert(block)
    started?()
    started = nil
  }

  // Resampling can overshoot even when every 48 kHz frame was in range.
  // Keep float headroom through conversion and trim both channels by the
  // same amount before quantization. Only the WAV writer sees this signal.
  private func convert(_ input: AVAudioPCMBuffer?) throws {
    guard let file, let resampler else { return }
    if converted == nil {
      converted = AVAudioPCMBuffer(pcmFormat:resampler.outputFormat,frameCapacity:8192)
    }
    guard let out = converted, let data = out.floatChannelData else { throw OutputFailure.recording(kAudio_ParamError) }
    var supplied = false
    while true {
      var error: NSError?
      out.frameLength = 0
      let status = resampler.convert(to:out,error:&error) { _,state in
        guard let input else { state.pointee = .endOfStream; return nil }
        if supplied { state.pointee = .noDataNow; return nil }
        supplied = true
        state.pointee = .haveData
        return input
      }
      if let error { throw error }
      guard status != .error else { throw OutputFailure.recording(kAudio_ParamError) }
      for i in 0..<Int(out.frameLength) {
        let peak = max(abs(data[0][i]),abs(data[1][i]))
        if peak > 0.97 {
          let excess = peak - 0.97
          let gain = (0.97 + 0.025*excess/(0.025+excess))/peak
          data[0][i] *= gain
          data[1][i] *= gain
        }
      }
      if out.frameLength > 0 { try check(ExtAudioFileWrite(file,out.frameLength,out.audioBufferList)) }
      if status != .haveData || out.frameLength == 0 { break }
    }
  }

  package func append(_ block: AVAudioPCMBuffer, written: (() -> Void)? = nil) {
    sink.submit(block, write: { [self] pcm in
      try write(pcm)
      written?()
    }) { [self] error in
      let notify = failure
      _ = close(drain:false)
      notify?(error)
    }
  }

  private func close(drain: Bool = true) -> String? {
    defer { destination = nil; file = nil; resampler = nil; converted = nil; started = nil; failure = nil }
    guard let file else { return nil }
    if drain {
      do { try convert(nil) }
      catch { ExtAudioFileDispose(file); return error.localizedDescription }
    }
    let status = ExtAudioFileDispose(file)
    return status == noErr ? nil : OutputFailure.recording(status).localizedDescription
  }

  package func finish(_ completion: @escaping @Sendable (String?) -> Void) {
    sink.stop()
    sink.queue.async { [self] in completion(close()) }
  }

  package func finishBeforeQuit() {
    sink.stop()
    sink.queue.sync { _ = close() }
  }
}
