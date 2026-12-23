import AudioToolbox
import AVFAudio
import Foundation

/// Audio Queue Services delivers packed stereo PCM and confirms presentation using driver callbacks.
final class RadioQueueOutput: RadioPlaybackOutput {
  struct QueueError: LocalizedError {
    let operation: String
    let status: OSStatus
    var errorDescription: String? { "The audio queue could not \(operation) (Core Audio \(status))." }
  }

  // Audio Queue returns buffers on a separate dispatch queue. The producer
  // holds no pool lock while it calls the driver, including during disposal.
  private final class BufferPool {
    private let lock = NSLock()
    private var free: [AudioQueueBufferRef] = []
    private var returns = 0
    var available: Bool { lock.withLock { !free.isEmpty } }
    var completed: Int { lock.withLock { returns } }
    func take() -> AudioQueueBufferRef? { lock.withLock { free.popLast() } }
    func put(_ buffer: AudioQueueBufferRef, completed: Bool) {
      lock.withLock {
        if completed { returns += 1 }
        free.append(buffer)
      }
    }
  }

  private static let blockFrames = 4096
  private let lead: Int64
  private let pool: BufferPool
  private let queue: AudioQueueRef
  let device: AudioOutputDevice?
  private(set) var timeline = RadioPresentationQueue()
  private var retired = 0
  private var started = false
  private let expectedUID: String
  private var confirmedDevice = false
  private(set) var failure: Error?

  init(route: RadioOutputRoute, volume: Float) throws {
    let device = route.device
    self.device = device
    // Follow Mac rebuilds the queue on a HAL route change. Bind a resolved
    // built-in speaker just like Bluetooth so the system cannot open a stale
    // default between resolution and start. AirPlay keeps its system session.
    let resolvedSpeaker = device.isBuiltIn && device.audioObjectID != kAudioObjectUnknown
    let bindingUID = device.isBluetooth || resolvedSpeaker ? device.id : route.pinnedUID
    // Do not pin the AirPlay bridge. Check where the default queue actually
    // opened, just as for an explicitly bound speaker.
    expectedUID = device.isBuiltIn || device.isAirPlay ? device.id : bindingUID
    lead = Int64(MixDeck.hz * (device.isAirPlay ? 3 : 0.5))
    let pool = BufferPool()
    self.pool = pool
    var format = AudioStreamBasicDescription(mSampleRate: MixDeck.hz, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian,
      mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
      mBitsPerChannel: 16, mReserved: 0)
    var created: AudioQueueRef?
    let callbacks = DispatchQueue(label: "4-4.radio.playback.buffers")
    let status = AudioQueueNewOutputWithDispatchQueue(&created, &format, 0, callbacks) { _, buffer in
      pool.put(buffer, completed: true)
    }
    guard status == noErr, let created else { throw QueueError(operation: "open the playback queue", status: status) }
    queue = created
    // Once both stored objects are initialized, deinit disposes the native
    // queue (and all of its buffers) on success or on any subsequent error.
    if !bindingUID.isEmpty {
      let name = bindingUID as CFString
      let binding = withExtendedLifetime(name) {
        var ref = Unmanaged.passUnretained(name)
        return AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &ref,
                                     UInt32(MemoryLayout.size(ofValue: ref)))
      }
      try Self.check(binding, "select the speaker")
    }
    try setVolume(volume)
    let slots = Int(lead) / Self.blockFrames + 2
    for _ in 0..<slots {
      var buffer: AudioQueueBufferRef?
      let allocation = AudioQueueAllocateBuffer(queue, UInt32(Self.blockFrames * 4), &buffer)
      guard allocation == noErr, let buffer else { throw QueueError(operation: "allocate playback audio", status: allocation) }
      pool.put(buffer, completed: false)
    }
  }

  private static func check(_ status: OSStatus, _ operation: String) throws {
    if status != noErr { throw QueueError(operation: operation, status: status) }
  }

  static func pack(_ pcm: AVAudioPCMBuffer, into storage: UnsafeMutableBufferPointer<Int16>) throws {
    let count = Int(pcm.frameLength)
    guard count > 0, pcm.format.sampleRate == MixDeck.hz, pcm.format.channelCount == 2,
          !pcm.format.isInterleaved, let channels = pcm.floatChannelData, storage.count >= count * 2 else {
      throw PlayerIssue("Invalid stereo mix for the audio queue.")
    }
    for c in 0..<2 {
      for i in 0..<count {
        let sample = channels[c][i]
        storage[2 * i + c] = sample.isFinite ? Int16(max(-32768, min(32767, (sample * 32768).rounded()))) : 0
      }
    }
  }

  var frame: Int64 {
    var time = AudioTimeStamp()
    guard started, AudioQueueGetCurrentTime(queue, nil, &time, nil) == noErr,
          time.mFlags.contains(.sampleTimeValid), time.mSampleTime.isFinite, time.mSampleTime >= 0 else { return 0 }
    return Int64(time.mSampleTime)
  }
  var needsAudio: Bool { pool.available && timeline.needsAudio(at: frame, lead: lead) }

  func enqueue(_ pcm: AVAudioPCMBuffer) throws {
    guard let buffer = pool.take() else { throw PlayerIssue("The playback queue is full.") }
    do {
      let samples = buffer.pointee.mAudioData.assumingMemoryBound(to: Int16.self)
      try Self.pack(pcm, into: UnsafeMutableBufferPointer(start: samples, count: Int(buffer.pointee.mAudioDataBytesCapacity) / 2))
      buffer.pointee.mAudioDataByteSize = pcm.frameLength * 4
      var stamp = AudioTimeStamp()
      try Self.check(AudioQueueEnqueueBufferWithParameters(queue, buffer, 0, nil, 0, 0, 0, nil, nil, &stamp),
                     "enqueue the stereo mix")
      let actualStart = stamp.mFlags.contains(.sampleTimeValid) && stamp.mSampleTime.isFinite
        ? max(0, Int64(stamp.mSampleTime)) : frame
      timeline.append(frames: pcm.frameLength, at: max(actualStart, timeline.nextFrame))
    } catch {
      pool.put(buffer, completed: false)
      throw error
    }
  }

  func presented() -> Int {
    // A returned buffer is reusable before the device necessarily plays it.
    // Require both a driver callback and the queue's playback sample time.
    let returned = pool.completed - retired
    guard started, returned > 0 else { return 0 }
    if !expectedUID.isEmpty && !confirmedDevice {
      do {
        let actual = try currentDeviceUID()
        guard actual == expectedUID else {
          let name = AudioDeviceCatalog.outputDevices().first { $0.id == actual }?.name ?? "an unknown output"
          throw PlayerIssue("Core Audio opened \(name) instead of \(device?.name ?? "the selected output").")
        }
        confirmedDevice = true
      } catch {
        failure = error
        return 0
      }
    }
    let count = timeline.presented(through: frame, limit: returned)
    retired += count
    return count
  }

  func setVolume(_ value: Float) throws {
    try Self.check(AudioQueueSetParameter(queue, kAudioQueueParam_Volume, value), "set station volume")
  }
  func play() throws {
    guard !started else { return }
    try Self.check(AudioQueueStart(queue, nil), "start playback")
    started = true
    confirmedDevice = false
  }
  func pause() {
    guard started else { return }
    let status = AudioQueuePause(queue)
    if status != noErr { failure = QueueError(operation: "pause playback", status: status) }
    started = false
  }
  private func currentDeviceUID() throws -> String {
    var uid: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout.size(ofValue: uid))
    try Self.check(AudioQueueGetProperty(queue, kAudioQueueProperty_CurrentDevice, &uid, &size), "read the playback device")
    guard let uid else { throw PlayerIssue("Core Audio did not identify the playback device.") }
    return uid.takeUnretainedValue() as String
  }

  var diagnostics: [String] {
    var running: UInt32 = 0
    var size = UInt32(MemoryLayout.size(ofValue: running))
    let status = AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &running, &size)
    let actual = try? currentDeviceUID()
    let actualName = actual.flatMap { id in AudioDeviceCatalog.outputDevices().first { $0.id == id }?.name }
    return ["Output engine: Core Audio playback queue",
            "Queue device: " + (actualName ?? actual ?? "unreported"),
            "Queue device confirmed: " + (confirmedDevice ? "yes" : "no"),
            "Queue running: " + (status == noErr ? String(running != 0) : "unreported"),
            "Buffers returned by driver: \(pool.completed)"]
  }
  deinit { AudioQueueDispose(queue, true) }
}
