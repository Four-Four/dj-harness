import AVFoundation
import RadioAudioRouting

/// The frame numbers belong to the final stereo mix, after tempo changes, transitions and speech.
struct RadioPresentationQueue {
  static let scale = CMTimeScale(MixDeck.hz)
  private(set) var nextFrame: Int64 = 0
  private var ends: [Int64] = []
  var pending: Int { ends.count }

  mutating func append(frames: AVAudioFrameCount, at start: Int64) {
    nextFrame = start + Int64(frames)
    ends.append(nextFrame)
  }

  mutating func presented(through frame: Int64, limit: Int = .max) -> Int {
    let count = ends.prefix(limit).prefix { $0 <= frame }.count
    ends.removeFirst(count)
    return count
  }

  func needsAudio(at frame: Int64, lead: Int64) -> Bool {
    nextFrame - frame < lead
  }
}

protocol RadioPlaybackOutput: AnyObject {
  var device: AudioOutputDevice? { get }
  var timeline: RadioPresentationQueue { get }
  var frame: Int64 { get }
  var needsAudio: Bool { get }
  var failure: Error? { get }
  var diagnostics: [String] { get }
  func enqueue(_ pcm: AVAudioPCMBuffer) throws
  func presented() -> Int
  func setVolume(_ value: Float) throws
  func play() throws
  func pause()
}

final class RadioMediaOutput: RadioPlaybackOutput {
  let device: AudioOutputDevice?
  let renderer: AVSampleBufferAudioRenderer
  private let clock: AVSampleBufferRenderSynchronizer
  private(set) var timeline = RadioPresentationQueue()
  private let lead: Int64
  private var flushObserver: NSObjectProtocol?
  private var started = false

  init(device: AudioOutputDevice?, pinnedUID: String, volume: Float) throws {
    let connection = try FFRadioAudioConnection(pinnedUID: pinnedUID.isEmpty ? nil : pinnedUID)
    renderer = connection.renderer
    clock = connection.clock
    self.device = device
    renderer.volume = volume
    lead = Int64(MixDeck.hz * ((device?.isAirPlay ?? true) ? 3 : 0.35))
    clock.delaysRateChangeUntilHasSufficientMediaData = false
  }

  var frame: Int64 {
    let time = clock.currentTime()
    return time.isNumeric ? max(0, CMTimeConvertScale(time, timescale: RadioPresentationQueue.scale,
                                                      method: .roundTowardZero).value) : 0
  }

  var needsAudio: Bool {
    renderer.isReadyForMoreMediaData && timeline.needsAudio(at: frame, lead: lead)
  }

  static func sampleBuffer(_ pcm: AVAudioPCMBuffer, at frame: Int64) throws -> CMSampleBuffer {
    var sample: CMSampleBuffer?
    let status = CMAudioSampleBufferCreateWithPacketDescriptions(
      allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
      refcon: nil, formatDescription: pcm.format.formatDescription, sampleCount: Int(pcm.frameLength),
      presentationTimeStamp: CMTime(value: frame, timescale: RadioPresentationQueue.scale),
      packetDescriptions: nil, sampleBufferOut: &sample)
    guard status == noErr, let sample else { throw PlayerIssue("Cannot create output samples (\(status)).") }
    let attached = CMSampleBufferSetDataBufferFromAudioBufferList(sample,
      blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
      flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment), bufferList: pcm.audioBufferList)
    guard attached == noErr else { throw PlayerIssue("Cannot attach the stereo mix (\(attached)).") }
    let ready = CMSampleBufferSetDataReady(sample)
    guard ready == noErr else { throw PlayerIssue("Cannot prepare output samples (\(ready)).") }
    return sample
  }

  func enqueue(_ pcm: AVAudioPCMBuffer) throws {
    let start = max(timeline.nextFrame, frame)
    let sample = try Self.sampleBuffer(pcm, at: start)
    renderer.enqueue(sample)
    timeline.append(frames: pcm.frameLength, at: start)
  }

  func presented() -> Int {
    guard renderer.status == .rendering else { return 0 }
    return timeline.presented(through: frame)
  }

  func observeFlush(on queue: DispatchQueue, flushed: @escaping () -> Void) {
    if flushObserver == nil {
      flushObserver = NotificationCenter.default.addObserver(forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
        object: renderer, queue: nil) { _ in queue.async { flushed() } }
    }
  }

  var failure: Error? {
    renderer.status == .failed ? renderer.error ?? PlayerIssue("The audio output stopped accepting samples.") : nil
  }
  var diagnostics: [String] { ["Output engine: Media renderer", "Renderer status: \(renderer.status.rawValue)"] }
  func setVolume(_ value: Float) { renderer.volume = value }

  func play() {
    guard clock.rate == 0 else { return }
    clock.setRate(1, time: started ? .invalid : .zero)
    started = true
  }

  func pause() {
    clock.setRate(0, time: .invalid)
  }

  deinit {
    if let flushObserver { NotificationCenter.default.removeObserver(flushObserver) }
    clock.setRate(0, time: .invalid)
    renderer.flush()
  }
}

enum RadioOutputStatus: Equatable {
  case idle, connecting, waitingForPlayback(String), active(String), failed(String)
}
