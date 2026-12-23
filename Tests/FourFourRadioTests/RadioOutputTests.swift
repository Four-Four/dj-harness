import AVFoundation
import AudioToolbox
import Testing
@testable import FourFourRadio

// These fixtures exercise the normal producer and retain its actual PCM. Only
// device discovery and delivery to the physical speaker are simulated.
final class RouteFixture {
  static let local = AudioOutputDevice(id: "built-in", audioObjectID: 12, name: "Speakers",
    outputChannelCount: 2, nominalSampleRate: 48_000, isSystemDefault: true, transport: kAudioDeviceTransportTypeBuiltIn)
  static let receiver = AudioOutputDevice(id: "receiver", audioObjectID: 32, name: "AirPlay",
    outputChannelCount: 2, nominalSampleRate: 48_000, isSystemDefault: false, transport: kAudioDeviceTransportTypeAirPlay)
  private let lock = NSLock()
  private var available: [AudioOutputDevice]
  private var opened = [RadioOutputRoute]()
  private var submitted: [(RadioOutputRoute, AVAudioPCMBuffer)] = []
  private var failingReceiver: Bool
  private var wrongQueueOnce = false
  func misrouteFirstQueue() { lock.withLock { wrongQueueOnce = true } }

  init(_ devices: [AudioOutputDevice], failingReceiver: Bool = false) {
    available = devices
    self.failingReceiver = failingReceiver
  }
  func replace(_ devices: [AudioOutputDevice]) { lock.withLock { available = devices } }
  func disconnectReceiver() { lock.withLock { failingReceiver = true } }
  func connectReceiver() { lock.withLock { failingReceiver = false } }
  var devices: [AudioOutputDevice] { lock.withLock { available } }
  var blocks: [(RadioOutputRoute, AVAudioPCMBuffer)] { lock.withLock { submitted } }
  var openings: [RadioOutputRoute] { lock.withLock { opened } }
  func output() -> Output {
    Output(devices: { self.devices }, openOutput: { route, _ in
      let wrong = self.lock.withLock {
        self.opened.append(route)
        defer { self.wrongQueueOnce = false }
        return self.wrongQueueOnce
      }
      return FixtureRenderer(route.device,wrong:wrong) { pcm in
        let disconnected = self.lock.withLock {
          self.submitted.append((route, pcm))
          return self.failingReceiver
        }
        if disconnected && route.device.isAirPlay { throw PlayerIssue("Receiver disconnected.") }
      }
    })
  }

  private final class FixtureRenderer: RadioPlaybackOutput {
    let device: AudioOutputDevice?
    let submit: (AVAudioPCMBuffer) throws -> Void
    var timeline = RadioPresentationQueue()
    let wrong: Bool
    init(_ device: AudioOutputDevice, wrong: Bool, submit: @escaping (AVAudioPCMBuffer) throws -> Void) {
      self.wrong = wrong
      self.device = device
      self.submit = submit
    }
    var frame: Int64 { timeline.nextFrame }
    var needsAudio: Bool { timeline.pending == 0 }
    var failure: Error?
    var diagnostics: [String] { [] }
    func enqueue(_ pcm: AVAudioPCMBuffer) throws {
      try submit(pcm)
      timeline.append(frames: pcm.frameLength, at: timeline.nextFrame)
    }
    func presented() -> Int {
      if wrong { failure = PlayerIssue("Queue opened the previous output."); return 0 }
      return timeline.presented(through: frame)
    }
    func setVolume(_ value: Float) {}
    func play() {}
    func pause() {}
  }
}

struct RadioOutputTests {
  private var selectedAirPlay: AudioOutputDevice {
    AudioOutputDevice(id: RouteFixture.receiver.id, audioObjectID: 32, name: "AirPlay",
      outputChannelCount: 2, nominalSampleRate: 44_100, isSystemDefault: true,
      transport: kAudioDeviceTransportTypeAirPlay)
  }

  @Test @MainActor func missingNotificationsDoNotStrandFollowMacOnTheOldDevice() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    defer { try? FileManager.default.removeItem(at:url) }
    let song = try musicFixture(at:url,blocks:300)
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState(), plays = [UUID]()
    output.onChange = { state = $0 }
    output.onPlayed = { id,_,_ in plays.append(id) }
    output.enqueue([song],replace:true,start:true)
    try await waitFor { state.routeStatus == .active("Speakers") }
    let first = state.head.playID
    hardware.replace([selectedAirPlay])
    try await waitFor { state.routeStatus == .active("AirPlay") }
    let other = selectedAirPlay
    let second = AudioOutputDevice(id:other.id,audioObjectID:other.audioObjectID,name:"Living Room",
      outputChannelCount:2,nominalSampleRate:other.nominalSampleRate,isSystemDefault:true,transport:other.transport)
    hardware.replace([second])
    try await waitFor { state.routeStatus == .active("Living Room") }
    hardware.replace([RouteFixture.local])
    try await waitFor { state.routeStatus == .active("Speakers") }
    #expect(plays == [try #require(first)])
    #expect(hardware.openings.map(\.device.name) == ["Speakers","AirPlay","Living Room","Speakers"])
  }

  @Test @MainActor func wrongDeviceOnFirstAirPlayCallbackRetriesTheSameUnheardBlock() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    defer { try? FileManager.default.removeItem(at:url) }
    let song = try musicFixture(at:url)
    let hardware = RouteFixture([selectedAirPlay,RouteFixture.local])
    hardware.misrouteFirstQueue()
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState(), plays = 0
    output.onChange = { state = $0 }
    output.onPlayed = { _,_,_ in plays += 1 }
    output.enqueue([song],replace:true,start:true)
    try await waitFor { state.routeStatus == .active("AirPlay") && plays > 0 }
    let blocks = hardware.blocks
    try #require(blocks.count >= 2)
    #expect(blocks[0].1 === blocks[1].1)
    #expect(hardware.openings.map(\.device.id) == ["receiver","receiver"])
    #expect(plays == 1)
  }

  @Test func idleAirPlayBridgeIsNotAnIndependentSpeaker() throws {
    let hardware = [RouteFixture.receiver, RouteFixture.local]
    let devices = AudioDeviceCatalog.playbackDevices(in: hardware)
    #expect(devices == [RouteFixture.local])
    // Earlier versions could persist the generic AirPlay UID.
    let old = try #require(RadioOutputRoute.resolve(RouteFixture.receiver.id, in: devices))
    #expect(old.device.isBuiltIn && old.pinnedUID.isEmpty)
    let active = AudioDeviceCatalog.playbackDevices(in: [selectedAirPlay])
    let restored = try #require(RadioOutputRoute.resolve(RouteFixture.receiver.id, in: active))
    #expect(restored.device.isAirPlay && restored.pinnedUID.isEmpty)
    #expect(AudioDeviceCatalog.playbackDevices(in: [RouteFixture.receiver]).isEmpty)
  }

  @Test @MainActor func airPlayMenuWaitsForSoundThenMovesTheCurrentPlay() async throws {
    let suite = "radio-airplay-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: url) }
    defaults.set(true, forKey: "folderMode")
    defaults.set(RouteFixture.local.id, forKey: "output")
    let song = try musicFixture(at: url)
    let hardware = RouteFixture([RouteFixture.local, RouteFixture.receiver])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    let station = Station(defaults: defaults, output: output)
    output.enqueue([song], replace: true, start: true)
    try await waitFor { station.audio.routeStatus == .active("Speakers") && station.audio.head.position > 0 }
    let play = station.audio.head.playID
    var requests = 0
    station.chooseAirPlay { requests += 1; return true }
    station.checkAirPlaySelection()
    #expect(station.waitingForAirPlay && requests == 1)
    #expect(station.device == RouteFixture.local.id && defaults.string(forKey: "output") == station.device)
    #expect(hardware.openings.allSatisfy { !$0.device.isAirPlay })
    let position = station.audio.head.position
    hardware.replace([selectedAirPlay, AudioOutputDevice(id: RouteFixture.local.id, audioObjectID: 12,
      name: "Speakers", outputChannelCount: 2, nominalSampleRate: 48_000, isSystemDefault: false,
      transport: kAudioDeviceTransportTypeBuiltIn)])
    output.devicesChanged()
    station.checkAirPlaySelection()
    try await waitFor { station.audio.routeStatus == .active("AirPlay") && station.audio.head.position > position }
    #expect(!station.waitingForAirPlay && station.device.isEmpty && defaults.string(forKey: "output") == "")
    #expect(station.audio.head.playID == play && hardware.openings.last?.pinnedUID == "")
    let before = hardware.openings.count
    station.chooseAirPlay { requests += 1; return true }
    try await waitFor { hardware.openings.count > before && station.audio.routeStatus == .active("AirPlay") }
    #expect(requests == 1 && station.audio.head.playID == play)
    hardware.replace([RouteFixture.local, RouteFixture.receiver])
    output.devicesChanged()
    try await waitFor { station.audio.routeStatus == .active("Speakers") }
    #expect(station.history.count == 1 && station.audio.head.playID == play)
  }

  @Test @MainActor func airPlayCancellationOrAnotherChoiceDoesNotOverwriteTheSelectedDevice() throws {
    let suite = "radio-cancel-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "folderMode")
    let hardware = RouteFixture([RouteFixture.local, RouteFixture.receiver])
    let station = Station(defaults: defaults, output: hardware.output())
    station.setOutputDevice("headphones")
    station.chooseAirPlay { false }
    #expect(station.device == "headphones" && !station.waitingForAirPlay)
    station.chooseAirPlay { true }
    station.cancelAirPlaySelection()
    hardware.replace([selectedAirPlay])
    station.checkAirPlaySelection()
    #expect(station.device == "headphones" && !station.waitingForAirPlay)
    hardware.replace([RouteFixture.local, RouteFixture.receiver])
    station.chooseAirPlay { true }
    station.setOutputDevice(RouteFixture.local.id)
    hardware.replace([selectedAirPlay])
    station.checkAirPlaySelection()
    #expect(defaults.string(forKey: "output") == RouteFixture.local.id && !station.waitingForAirPlay)
  }

  @Test @MainActor func newlySelectedAirPlayRetriesBeforeSendingTheMixToSpeakers() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    defer { try? FileManager.default.removeItem(at: url) }
    let song = try musicFixture(at: url)
    let local = AudioOutputDevice(id: "built-in", audioObjectID: 12, name: "Speakers",
      outputChannelCount: 2, nominalSampleRate: 48_000, isSystemDefault: false, transport: kAudioDeviceTransportTypeBuiltIn)
    let hardware = RouteFixture([selectedAirPlay, local], failingReceiver: true)
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState()
    output.onChange = { state = $0 }
    output.enqueue([song], replace: true, start: true)
    try await waitFor { !hardware.blocks.isEmpty }
    hardware.connectReceiver()
    try await waitFor { state.routeStatus == .active("AirPlay") && state.head.position > 0 }
    let attempts = hardware.blocks
    #expect(attempts.count >= 2 && attempts.allSatisfy { $0.0.device.isAirPlay && $0.0.pinnedUID.isEmpty })
    #expect(attempts[0].1 === attempts[1].1)
  }

  @Test func followMacOutputSetupRunsEvenWithoutAnAudioDevice() throws {
    let device = AudioDeviceCatalog.output(for: "", in: AudioDeviceCatalog.outputDevices())
    do {
      let media = try RadioMediaOutput(device: device, pinnedUID: "", volume: 0)
      #expect(media.renderer.audioOutputDeviceUniqueID == nil)
    } catch let error as NSError {
      // Without the Mac playback service AVFoundation can return a nil renderer.
      // This path must also run on test hosts that cannot play the fixture.
      #expect(device == nil)
      #expect(error.domain == "RadioAudioRouting.output")
      #expect(error.localizedDescription == "The Mac audio playback service is unavailable.")
    }
  }

  @Test(arguments: [1, 2, 63, 64, 129, 4096])
  func mediaOutputPreservesStereoSamplesAndFrameTimes(frames: Int) throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: MixDeck.hz, channels: 2))
    let count = AVAudioFrameCount(frames)
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
    pcm.frameLength = count
    let channels = try #require(pcm.floatChannelData)
    for i in 0..<frames {
      channels[0][i] = Float(i)
      channels[1][i] = Float(-1 - i)
    }
    let sample = try RadioMediaOutput.sampleBuffer(pcm, at: 4800)
    #expect(CMSampleBufferDataIsReady(sample) && sample.numSamples == frames)
    #expect(sample.presentationTimeStamp == CMTime(value: 1, timescale: 10))
    #expect(sample.duration == CMTime(value: Int64(frames), timescale: 48000))
    let received = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
    received.frameLength = count
    let copied = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames),
                                                            into: received.mutableAudioBufferList)
    #expect(copied == noErr)
    for c in 0..<2 {
      #expect(Array(UnsafeBufferPointer(start: received.floatChannelData![c], count: frames)) ==
              Array(UnsafeBufferPointer(start: channels[c], count: frames)))
    }
  }

  @Test func airPlayQueueGetsSignedInterleavedStereoAtStationRate() throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: MixDeck.hz, channels: 2))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 6))
    pcm.frameLength = 6
    let channels = try #require(pcm.floatChannelData)
    let left: [Float] = [0, 0.5, -1, 1.1, .nan, 0.25]
    let right: [Float] = [-0.5, 0, 1, -1.1, 0.125, -.infinity]
    for i in left.indices { channels[0][i] = left[i]; channels[1][i] = right[i] }
    var packed = [Int16](repeating: 123, count: 14)
    try packed.withUnsafeMutableBufferPointer { try RadioQueueOutput.pack(pcm, into: $0) }
    #expect(packed == [0, -16384, 16384, 0, -32768, 32767, 32767, -32768, 0, 4096, 8192, 0, 123, 123])
  }

  @Test(arguments: [kAudioDeviceTransportTypeAirPlay, kAudioDeviceTransportTypeBuiltIn])
  func nativeQueueAcceptsTheMixBeforePlaybackStarts(transport: UInt32) throws {
    let expected = AudioOutputDevice(id: "queue-fixture", audioObjectID: 0, name: "Test speaker",
      outputChannelCount: 2, nominalSampleRate: MixDeck.hz, isSystemDefault: true, transport: transport)
    let output = try Output.openDevice(.init(device: expected, pinnedUID: ""), volume: 0)
    #expect(output is RadioQueueOutput)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: MixDeck.hz, channels: 2))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
    let channels = try #require(pcm.floatChannelData)
    for i in 0..<4096 {
      channels[0][i] = 0.3 * Float(sin(Double(i) * 0.04))
      channels[1][i] = -channels[0][i]
    }
    for n in [4096, 128] {
      pcm.frameLength = AVAudioFrameCount(n)
      try output.enqueue(pcm)
    }
    #expect(output.timeline.nextFrame == 4224 && output.timeline.pending == 2)
    #expect(output.presented() == 0 && output.frame == 0 && output.needsAudio)
  }

  @Test(arguments: [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE])
  func bluetoothUsesTheDeviceQueueEvenWhenFollowingMac(transport: UInt32) throws {
    let headphones = AudioOutputDevice(id: "missing-bt-" + UUID().uuidString, audioObjectID: 0,
      name: "Test headphones", outputChannelCount: 2, nominalSampleRate: 44_100,
      isSystemDefault: true, transport: transport)
    for preference in ["", headphones.id] {
      let route = try #require(RadioOutputRoute.resolve(preference, in: [headphones]))
      do {
        let output = try Output.openDevice(route, volume: 0)
        #expect(output is RadioQueueOutput)
      } catch let error as RadioQueueOutput.QueueError {
        // HAL can reject the deliberately absent UID during binding, before start.
        #expect(error.operation == "select the speaker")
      }
    }
  }

  @Test(arguments: [false, true])
  func builtInSpeakerUsesTheDeviceQueue(pinned: Bool) throws {
    let actual = AudioDeviceCatalog.outputDevices().first(where: \.isBuiltIn)
    let fixture = AudioOutputDevice(id: "missing-speaker-" + UUID().uuidString, audioObjectID: 0, name: "Test speakers",
      outputChannelCount: 2, nominalSampleRate: 48_000, isSystemDefault: true, transport: kAudioDeviceTransportTypeBuiltIn)
    let speaker = actual ?? fixture
    let route = RadioOutputRoute(device: speaker, pinnedUID: pinned ? speaker.id : "")
    do {
      let output = try Output.openDevice(route, volume: 0)
      #expect(output is RadioQueueOutput)
    } catch let error as RadioQueueOutput.QueueError {
      #expect(actual == nil && pinned && error.operation == "select the speaker")
    }
  }

  @Test func wirelessRequiresReturnedBuffersAndDeviceTimeToAdvanceHistory() {
    var queue = RadioPresentationQueue()
    queue.append(frames: 4096, at: 0)
    queue.append(frames: 400, at: 4096)
    #expect(queue.presented(through: 48000, limit: 0) == 0)
    #expect(queue.presented(through: 4000, limit: 2) == 0)
    #expect(queue.presented(through: 48000, limit: 1) == 1 && queue.pending == 1)
    #expect(queue.presented(through: 4496, limit: 1) == 1)
  }

  @Test func wirelessPresentationRetainsThreeSecondsOfUnheardAudioDuringStartup() {
    var queue = RadioPresentationQueue()
    let lead: Int64 = 144000
    while queue.needsAudio(at: 0, lead: lead) { queue.append(frames: 4096, at: queue.nextFrame) }
    #expect(queue.pending == 36)
    #expect(queue.presented(through: 0) == 0)
    #expect(queue.presented(through: 4095) == 0)
    #expect(queue.presented(through: 4096) == 1)
    #expect(queue.presented(through: 96000) == 22)
    #expect(queue.pending == 13 && queue.needsAudio(at: 96000, lead: lead))
  }

  @Test(.enabled(if: AudioDeviceCatalog.defaultOutputDeviceID() != nil, "Requires a Mac sound output"))
  @MainActor func defaultDevicePlaysTheMixThroughItsSelectedOutput() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    defer { try? FileManager.default.removeItem(at: dir) }
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: MixDeck.hz, channels: 2))
    do {
      let file = try AVAudioFile(forWriting: dir, settings: format.settings)
      let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
      pcm.frameLength = pcm.frameCapacity
      let channels = try #require(pcm.floatChannelData)
      for i in 0..<4096 {
        channels[0][i] = Float(sin(Double(i) * 0.02)) * 0.1
        channels[1][i] = -channels[0][i]
      }
      for _ in 0..<96 { try file.write(from: pcm) }
    }
    let output = Output()
    output.setVolume(0)
    defer { output.setPlaying(false) }
    var state = OutputState()
    var plays = 0
    output.onChange = { state = $0 }
    output.onPlayed = { _, _, _ in plays += 1 }
    output.enqueue([Song(id: "probe", title: "Route probe", url: dir)], replace: true, start: true)
    let deadline = ContinuousClock.now + .seconds(15)
    while state.head.position < 0.25, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(40))
    }
    guard case .active = state.routeStatus else {
      let details = await withCheckedContinuation { result in
        output.readOutputDetails { result.resume(returning: $0) }
      }
      Issue.record("Playback did not start on the default device. \(details)")
      return
    }
    #expect(plays == 1 && state.head.position >= 0.25)
    if let route = state.playbackRoute, route.device.isBuiltIn || route.device.isBluetooth {
      let report = await withCheckedContinuation { result in output.readOutputDetails { result.resume(returning: $0) } }
      #expect(report.contains("Output engine: Core Audio playback queue"))
      #expect(report.contains("Queue device: " + route.device.name))
      #expect(report.contains("Queue running: true"))
      #expect(!report.contains("Buffers returned by driver: 0\n"))
    }
  }

  @Test func systemRouteFollowsTheReceiverAndPinnedRoutesStayPinned() {
    func device(_ uid: String, _ number: UInt32, primary: Bool) -> AudioOutputDevice {
      AudioOutputDevice(id: uid, audioObjectID: number, name: uid, outputChannelCount: 2,
                        nominalSampleRate: 44100, isSystemDefault: primary)
    }
    let local = device("Built-in", 12, primary: true)
    let receiver = device("AirPlay", 32, primary: false)
    #expect(AudioDeviceCatalog.output(for: "", in: [receiver, local]) == local)
    #expect(AudioDeviceCatalog.output(for: "AirPlay", in: [receiver, local]) == receiver)
    let reconnected = device("AirPlay", 47, primary: true)
    #expect(AudioDeviceCatalog.output(for: "", in: [device("Built-in", 12, primary: false), reconnected]) == reconnected)
    #expect(AudioDeviceCatalog.output(for: "AirPlay", in: [local]) == nil)
  }

  private func musicFixture(at url: URL, blocks: Int = 100) throws -> Song {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
    pcm.frameLength = pcm.frameCapacity
    let channels = try #require(pcm.floatChannelData)
    for i in 0..<4096 {
      channels[0][i] = Float(sin(Double(i) * 0.02)) * 0.1
      channels[1][i] = -channels[0][i]
    }
    for _ in 0..<blocks { try file.write(from: pcm) }
    return Song(id: "fixture", title: "Radio fixture", url: url)
  }

  @MainActor private func waitFor(seconds: Int = 3, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(condition())
  }

  @Test @MainActor func relaunchWithAbsentAirPlayRestoresPausedAndUsesMacThenTheSelectedSpeaker() async throws {
    let domain = "radio-output-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: domain))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder); defaults.removePersistentDomain(forName: domain) }
    defaults.set(true, forKey: "folderMode")
    defaults.set(folder.path, forKey: "musicFolder")
    defaults.set(RouteFixture.receiver.id, forKey: "output")
    _ = try musicFixture(at: folder.appendingPathComponent("Track.wav"))
    let song = try #require(try await LibraryReader.folder(folder).songs.first)
    var play = PlayedTrack(song, at: Date(), id: UUID())
    play.resumePosition = 1.5
    let history = try JSONSerialization.jsonObject(with: JSONEncoder().encode([play]))
    defaults.set(try JSONSerialization.data(withJSONObject: ["history": history, "lines": [], "notes": ""] as Object),
                 forKey: "station")

    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    let station = Station(defaults: defaults, output: output)
    try await waitFor { station.audio.head.playID == play.id }
    #expect(!station.audio.playing && station.audio.head.position == 1.5 && hardware.blocks.isEmpty)
    station.toggle()
    try await waitFor { station.audio.routeStatus == .active("Speakers") && station.audio.head.position > 1.5 }
    #expect(hardware.blocks.first?.0.pinnedUID == "" && station.device == RouteFixture.receiver.id)
    hardware.replace([RouteFixture.local, RouteFixture.receiver])
    output.devicesChanged()
    try await waitFor { station.audio.routeStatus == .active("AirPlay") }
    station.setOutputDevice(RouteFixture.local.id)
    try await waitFor { station.audio.routeStatus == .active("Speakers") }
    #expect(hardware.blocks.last?.0.pinnedUID == RouteFixture.local.id)
    #expect(station.history.map(\.id) == [play.id] && station.audio.head.playID == play.id)
  }

  @Test @MainActor func failedReceiverReplaysItsUnheardPCMOnTheMacOutput() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    defer { try? FileManager.default.removeItem(at: url) }
    let song = try musicFixture(at: url)
    let hardware = RouteFixture([RouteFixture.local, RouteFixture.receiver], failingReceiver: true)
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState()
    var plays = 0
    output.onChange = { state = $0 }
    output.onPlayed = { _, _, _ in plays += 1 }
    output.setRoute(RouteFixture.receiver.id)
    output.enqueue([song], replace: true, start: true)
    try await waitFor { state.routeStatus == .active("Speakers") }
    let attempts = hardware.blocks
    let rejected = try #require(attempts.first { $0.0.device.isAirPlay })
    let accepted = try #require(attempts.first { $0.0.device == RouteFixture.local })
    #expect(rejected.1 === accepted.1 && accepted.0.pinnedUID.isEmpty && plays == 1)
    #expect(state.head.position > 0)
  }

  @Test(arguments: [false, true], [false, true]) @MainActor
  func playAfterPauseResolvesAirPlayAgainWithoutADeviceNotification(staleDefault: Bool, pinned: Bool) async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    defer { try? FileManager.default.removeItem(at: url) }
    let song = try musicFixture(at: url)
    let receiver = AudioOutputDevice(id: RouteFixture.receiver.id, audioObjectID: 32, name: "AirPlay",
      outputChannelCount: 2, nominalSampleRate: 48_000, isSystemDefault: true, transport: kAudioDeviceTransportTypeAirPlay)
    let local = AudioOutputDevice(id: RouteFixture.local.id, audioObjectID: 12, name: "Speakers",
      outputChannelCount: 2, nominalSampleRate: 48_000, isSystemDefault: false, transport: kAudioDeviceTransportTypeBuiltIn)
    let hardware = RouteFixture([receiver, local])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState()
    var plays = [UUID]()
    output.onChange = { state = $0 }
    output.onPlayed = { id, _, _ in plays.append(id) }
    if pinned { output.setRoute(receiver.id) }
    output.enqueue([song], replace: true, start: true)
    try await waitFor { state.routeStatus == .active("AirPlay") && state.head.position > 0 }
    output.setPlaying(false)
    try await waitFor { !state.playing }
    let paused = state.head
    if staleDefault {
      hardware.disconnectReceiver()
    } else {
      hardware.replace([RouteFixture.local])
    }

    // The receiver changed while paused. Play is the only signal to the producer.
    output.setPlaying(true)
    try await waitFor { state.routeStatus == .active("Speakers") && state.head.position > paused.position }
    let firstLocal = try #require(hardware.blocks.first { $0.0.device.id == local.id })
    #expect(firstLocal.0.pinnedUID == (staleDefault ? local.id : ""))
    if staleDefault {
      hardware.replace([RouteFixture.local])
      output.devicesChanged()
      try await waitFor { state.routeStatus == .active("Speakers") && state.playbackRoute?.pinnedUID == "" }
    }
    #expect(state.head.playID == paused.playID && state.head.song?.id == song.id)
    #expect(plays == [try #require(paused.playID)])
  }

  @Test @MainActor func wakeDiscardsThePausedRendererEvenWhenTheDeviceListIsUnchanged() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    defer { try? FileManager.default.removeItem(at: url) }
    let song = try musicFixture(at: url)
    let hardware = RouteFixture([RouteFixture.local, RouteFixture.receiver])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState()
    output.onChange = { state = $0 }
    output.setRoute(RouteFixture.receiver.id)
    output.enqueue([song], replace: true, start: true)
    try await waitFor { state.routeStatus == .active("AirPlay") && state.head.position > 0 }
    output.setPlaying(false)
    try await waitFor { !state.playing }
    let paused = state.head

    output.systemDidWake()
    let details = await withCheckedContinuation { result in
      output.readOutputDetails { result.resume(returning: $0) }
    }
    #expect(details.contains("Output engine: not open"))
    #expect(!state.playing && state.head.position == paused.position && hardware.openings.count == 1)

    output.setPlaying(true)
    try await waitFor { state.routeStatus == .active("AirPlay") && state.head.position > paused.position }
    #expect(hardware.openings.map(\.device.id) == [RouteFixture.receiver.id, RouteFixture.receiver.id])
    #expect(state.head.playID == paused.playID)
  }

  @Test @MainActor func followMacSwitchesFromAirPlayEvenWhenTheHardwareNumberIsReused() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    defer { try? FileManager.default.removeItem(at: url) }
    let song = try musicFixture(at: url)
    let wireless = AudioOutputDevice(id: "wireless", audioObjectID: RouteFixture.local.audioObjectID,
      name: "AirPlay", outputChannelCount: 2, nominalSampleRate: 48_000, isSystemDefault: true, transport: kAudioDeviceTransportTypeAirPlay)
    let hardware = RouteFixture([wireless])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var state = OutputState()
    output.onChange = { state = $0 }
    output.enqueue([song], replace: true, start: true)
    try await waitFor { state.routeStatus == .active("AirPlay") }
    hardware.replace([RouteFixture.local])
    output.devicesChanged()
    try await waitFor { state.routeStatus == .active("Speakers") }
    let position = state.head.position
    output.devicesChanged(serviceRestarted: true)
    try await waitFor { state.routeStatus == .active("Speakers") && state.head.position > position }
    #expect(hardware.blocks.allSatisfy { $0.0.pinnedUID.isEmpty })
    #expect(hardware.openings.map(\.device.id) == [wireless.id, RouteFixture.local.id, RouteFixture.local.id])
  }

  @Test(arguments: [true, false]) @MainActor
  func outputReturnsAfterRetriesRespectPlayOrPause(pause: Bool) async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    defer { try? FileManager.default.removeItem(at: url) }
    let song = try musicFixture(at: url)
    let hardware = RouteFixture([])
    let output = hardware.output()
    defer { output.setPlaying(false) }
    var last = OutputState()
    var heard = false
    output.onChange = { last = $0 }
    output.onPlayed = { _, _, _ in heard = true }
    output.setRoute(RouteFixture.receiver.id)
    output.enqueue([song], replace: true, start: true)
    try await waitFor(seconds: 12) { if case .failed = last.routeStatus { true } else { false } }
    #expect(last.head.song?.id == song.id && last.head.position == 0 && !heard && last.playing)
    if pause { output.setPlaying(false) }
    hardware.replace([RouteFixture.local])
    if pause { output.devicesChanged() } else { output.setRoute(RouteFixture.local.id) }
    try await waitFor { last.playbackRoute?.device == RouteFixture.local }
    if pause {
      #expect(!last.playing && hardware.blocks.isEmpty && !heard)
    } else {
      try await waitFor { last.routeStatus == .active("Speakers") && last.head.position > 0 }
      #expect(last.playing && heard)
    }
  }

  @Test @MainActor func outputSelectionPersistsWithoutAConnectedModel() throws {
    let suite = "radio-output-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "folderMode")
    let station = Station(defaults: defaults)
    let previousModel = station.model
    station.setOutputDevice("offline-test-speaker")
    #expect(station.device == "offline-test-speaker" && defaults.string(forKey: "output") == station.device)
    #expect(station.model == previousModel && station.lines.isEmpty && !station.working)
    station.setOutputDevice("")
    #expect(defaults.string(forKey: "output") == "")
  }
}

extension RadioOutputTests {
  @Test @MainActor func hourlySpendingRunsScheduledVisitThenFallsBackToLocalMusic() async throws {
    let suite = "radio-balance-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.set(true, forKey: "folderMode")
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".caf")
    defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: file) }
    _ = try musicFixture(at: file, blocks: 600)
    let records = ["a","b","c","d","e","f"].map { Song(id:$0, title:"Song " + $0, genre:"House", duration:51, url:file) }
    let material = Song(id:"solo", title:"Song (Acapella)", duration:51, url:file)
    let library = Catalog(records + [material])
    let fixture = RouteFixture([RouteFixture.local])
    let output = fixture.output()
    defer { output.setPlaying(false) }
    var clock = ContinuousClock.now
    var calls = 0
    var director = Director(provider:.openAI, model:"gpt-6.3-astra", key:"fixture", web:false)
    director.transport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let input = try #require(body["input"] as? [Object])
      let context = try AstraPayload.station(input)
      let name: String, args: Object
      switch calls {
      case 1: name = "list_tracks"; args = [:]
      case 2:
        name = "choose_tracks"
        args = ["ids":["a","b","c"],"check_back":["seconds":10, "purpose":"Check a transition"] as Object]
      case 3:
        #expect(context["trigger"] as? String == "scheduled visit")
        name = "reply"
        args = ["activity":"Checked the mix.", "check_back":["seconds":1, "purpose":"Check again"] as Object]
      default: throw PlayerIssue("Unapproved request")
      }
      let block: Object = ["type":"function_call","call_id":UUID().uuidString,"name":name,
                           "arguments":try Director.json(args)]
      let response: Object = ["output":[block], "usage":["input_tokens":calls == 3 ? 248000 : 1000, "output_tokens":0]]
      return (try JSONSerialization.data(withJSONObject:response),
              HTTPURLResponse(url:request.url!, statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let station = Station(defaults:defaults,output:output,now:{ clock },directorFactory:{ director })
    station.catalog = library
    station.send("Play house")
    try await waitFor { station.audio.playing && station.audio.upcoming.count == 2 && !station.working }
    #expect(station.researchBudget.question == nil && calls == 2)
    clock = clock.advanced(by: .seconds(15))
    try await waitFor { calls == 3 && !station.working && !station.spending.mayStart }
    #expect(station.spending.spent == 2 && station.audio.head.song?.id == "a")
    station.skip()
    try await waitFor(seconds: 6) { station.audio.head.song?.id == "b" && station.audio.upcoming.count >= 2 }
    #expect(station.audio.upcoming.first?.id == "c")
    #expect(!station.audio.upcoming.contains { $0.id == material.id })
    #expect(station.audio.playing && calls == 3)
    station.send("Play something else")
    #expect(!station.working && calls == 3)
    station.resetSession()
    #expect(DJSpending(defaults).spent == 2)
  }

  @Test @MainActor func mixFeedbackReachesChatAndAnswerRevisesExistingDecks() async throws {
    let suite = "radio-mix-feedback-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.set(true, forKey: "folderMode")
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".caf")
    defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: file) }
    _ = try musicFixture(at: file, blocks: 480)
    let library = Catalog(["a","b","c"].map { Song(id: $0, title: "Song " + $0, duration: 40, url: file) })
    let fixture = RouteFixture([RouteFixture.local])
    let output = fixture.output()
    defer { output.setPlaying(false) }
    let question = "After Song a into Song b, go for 16 bars or 32?"
    var director = Director(provider: .openAI, model: "fixture", key: "test", web: false)
    var calls = 0
    director.transport = { request in
      calls += 1
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let input = try #require(body["input"] as? [Object])
      let text = try #require(input.first?["content"] as? String)
      let context = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
      let tool: String, args: Object
      if context["trigger"] as? String == "background refill" {
        let heard = try #require(context["mix_feedback_due"] as? [String:String])
        #expect(heard["from"] == "Song a" && heard["to"] == "Song b")
        tool = "reply"
        args = ["mix_question":question, "suggested_mix_preferences":"Never save this"]
      } else if (context["listener_messages_oldest_first"] as? [String])?.last == "16" {
        #expect((context["conversation"] as? [[String:String]])?.dropLast().last?["text"] == question)
        tool = "reply"
        args = ["message":"Sixteen it is.", "suggested_mix_preferences":"Prefer 16-bar overlaps.",
                "mix_intents":[["id":"b","preferred_overlap_bars":16,"exit_before":32] as Object]]
      } else if input.count == 1 {
        tool = "list_tracks"
        args = [:]
      } else {
        tool = "choose_tracks"
        args = ["ids":["a","b","c"], "mix_intents":[["id":"a","exit_before":2.5] as Object]]
      }
      let block: Object = ["type":"function_call","name":tool,"call_id":UUID().uuidString,
                           "arguments":try Director.json(args)]
      return (try JSONSerialization.data(withJSONObject: ["output":[block]]),
              HTTPURLResponse(url:request.url!, statusCode:200, httpVersion:nil, headerFields:nil)!)
    }
    let station = Station(defaults: defaults, output: output, directorFactory: { director })
    station.catalog = library
    station.send("Start radio")
    try await waitFor(seconds: 7) { station.lines.last?.text == question }
    #expect(station.mixPreferences.suggestion == nil && station.researchBudget.question != nil)
    #expect(station.audio.head.song?.id == "b" && !fixture.blocks.isEmpty)
    let play = station.audio.head.playID
    station.send("16")
    try await waitFor { station.audio.head.song?.mixIntent.overlapBars == 16 }
    #expect(station.audio.head.playID == play && station.audio.playing)
    #expect(station.audio.upcoming.map(\.id) == ["c"] && station.audio.head.song?.mixIntent.exitBefore == 32)
    #expect(station.researchBudget.remaining == 0 && station.researchBudget.used == 0)
    #expect(station.mixPreferences.guidance.isEmpty && station.mixPreferences.suggestion == "Prefer 16-bar overlaps.")
    #expect(calls == 4)
  }

  @Test @MainActor func newChatCompletesTheActiveBlendAndDropsTheFollowingTrack() async throws {
    let name = "radio-in-mix-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:name))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".caf")
    defer { defaults.removePersistentDomain(forName:name); try? FileManager.default.removeItem(at:url) }
    defaults.set(true,forKey:"folderMode")
    _ = try musicFixture(at:url,blocks:360)
    let songs = ["a","b","c"].map { Song(id:$0,title:$0,url:url) }
    let output = RouteFixture([RouteFixture.local]).output()
    defer { output.setPlaying(false) }
    let station = Station(defaults:defaults,output:output)
    station.researchBudget.stop()
    output.enqueue(songs,replace:true,start:true)
    try await waitFor { station.audio.upcoming.count == 2 && station.audio.head.incoming?.id == "b" }
    output.next()
    try await waitFor { !station.audio.head.mix.isEmpty }
    station.newChat()
    try await waitFor { !station.audio.upcoming.contains(where:{ $0.id == "c" }) }
    try await waitFor(seconds:6) { station.audio.head.song?.id == "b" }
    #expect(station.audio.playing && station.audio.upcoming.isEmpty && station.audio.head.incoming == nil)
    #expect(station.researchBudget.disabled && !station.working && station.lines.isEmpty)
    #expect(station.history.map(\.trackID) == ["a","b"])
  }

  @Test @MainActor func newChatKeepsMusicAndActivityAndCancelsOldRefill() async throws {
    let name = "radio-fresh-chat-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:name))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    defer { defaults.removePersistentDomain(forName:name); try? FileManager.default.removeItem(at:root) }
    defaults.set(true,forKey:"folderMode")
    defaults.set(root.path,forKey:"musicFolder")
    let tone = try musicFixture(at:root.appendingPathComponent("Track.wav"),blocks:360)
    let first = try #require(try await LibraryReader.folder(root).songs.first)
    let second = Song(id:"b", title:"Second", url:tone.url)
    let device = RouteFixture([RouteFixture.local])
    let output = device.output()
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish(); output.setPlaying(false) }
    var refills = 0
    var director = Director(provider:.openAI,model:"gpt-6.3-astra",key:"test",web:false)
    director.transport = { request in
      let body = try #require(try JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let input = try #require(body["input"] as? [Object])
      let context = try AstraPayload.station(input)
      let conversation = try #require(context["conversation"] as? [[String:String]])
      let prompts = conversation.compactMap { $0["role"] == "listener" ? $0["text"] : nil }
      let block: Object
      if context["trigger"] as? String == "background refill" {
        refills += 1
        for await _ in gate.stream { break }
        // Simulate a response that returns after cancellation.
        block = ["type":"message","content":[["type":"output_text","text":"Stale reply"]]]
      } else if prompts.last == "Start fresh" {
        #expect(prompts == ["Start fresh"])
        #expect(conversation.count == 1 && context["earlier_listener_messages_oldest_first"] == nil)
        #expect(context["notebook"] as? String == "" && context["set_plan"] as? String == "")
        #expect((context["up_next"] as? [Object])?.isEmpty == true)
        #expect((context["recent_plays"] as? [Object])?.first?["id"] as? String == first.id)
        block = ["type":"message","content":[["type":"output_text","text":"Ready."]]]
      } else {
        let listed = input.contains { $0["type"] as? String == "function_call_output" }
        let args: Object = listed ?
          ["ids":[first.id,second.id],"notebook":"Old direction","set_plan":"Find more dub",
           "reason":"First choice","mix_intents":[["id":first.id,"play_through":8] as Object]] : [:]
        block = ["type":"function_call","call_id":UUID().uuidString,
                 "name":listed ? "choose_tracks" : "list_tracks","arguments":try Director.json(args)]
      }
      return (try JSONSerialization.data(withJSONObject:["output":[block]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let station = Station(defaults:defaults,output:output,directorFactory:{ director })
    try await waitFor { !station.indexing }
    station.catalog = Catalog([first,second])
    station.send("Play dub")
    try await waitFor { refills == 1 && station.history.count == 1 && !station.audio.preparing }
    let play = try #require(station.audio.head.playID)
    let oldActivity = try #require(station.work.history.first?.id)
    let logs = station.conversations.playback.entries.count
    #expect(station.audio.upcoming.map(\.id) == ["b"] && station.setPlan == "Find more dub")
    #expect(station.notes == "Old direction" && logs > 0)
    station.recording.start(in:root)
    defer { station.recording.finishBeforeQuit() }
    let position = station.audio.head.position
    station.newChat()
    gate.continuation.yield(())
    try await waitFor { station.audio.upcoming.isEmpty && station.audio.head.position > position }
    #expect(station.audio.head.playID == play && station.audio.playing && station.recording.active != nil)
    #expect(station.audio.head.song?.mixIntent == MixIntent() && station.audio.head.schedule == nil)
    #expect(!station.working && station.lines.isEmpty && station.notes.isEmpty && station.setPlan.isEmpty)
    #expect(station.work.history.last?.id == oldActivity && station.work.history.first?.outcome == "Stopped")
    #expect(station.conversations.playback.entries.count == logs && !station.conversations.playback.active)
    #expect(station.history.map(\.id) == [play] && refills == 1)
    station.savePlaybackPosition()
    let other = device.output()
    defer { other.setPlaying(false) }
    let restored = Station(defaults:defaults,output:other,directorFactory:{ director })
    try await waitFor { restored.audio.head.playID == play }
    #expect(restored.lines.isEmpty && restored.notes.isEmpty && restored.setPlan.isEmpty)
    #expect(restored.history.map(\.id) == [play] && restored.work.history.last?.id == oldActivity)
    restored.toggle()
    try await waitFor { restored.audio.playing && restored.audio.head.position > position }
    #expect(!restored.working && restored.audio.upcoming.isEmpty && refills == 1)
    station.send("Start fresh")
    try await waitFor { !station.working }
    #expect(station.lines.map(\.text) == ["Start fresh","Ready."])
  }

  @Test @MainActor func cloudRefillKeepsAReadyDeckAndHonoursPauseAndSetPlan() async throws {
    let domain = "radio-director-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: domain))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: domain) }
    defaults.set(true, forKey: "folderMode")
    defaults.set(true, forKey: "conservativeMixPoints")
    let audio = try musicFixture(at: root.appendingPathComponent("tone.wav"))
    let songs = ["a", "b", "c", "broken"].map { id in
      Song(id: id, title: "Record " + id, url: id == "broken" ? root.appendingPathComponent("missing.wav") : audio.url)
    }
    let fixture = RouteFixture([RouteFixture.local])
    let output = fixture.output()
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish(); output.setPlaying(false) }
    var director = Director(provider: .openAI, model: "gpt-6.3-astra", key: "fake-key", web: false)
    director.transport = { request in
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let turns = try #require(body["input"] as? [Object])
      let context = try AstraPayload.station(turns)
      let automatic = context["trigger"] as? String == "background refill"
      let name: String, args: Object
      if !turns.contains(where: { $0["type"] as? String == "function_call_output" }) {
        name = "list_tracks"
        args = [:]
      } else {
        name = "choose_tracks"
        let missing = (context["conversation"] as? [[String:String]])?.last?["text"] == "New direction"
        if automatic {
          #expect(context["set_plan"] as? String == "Try dub next")
          #expect((context["up_next"] as? [Object])?.first?["id"] as? String == "b")
          for await _ in gate.stream { break }
          try Task.checkCancellation()
        }
        let ids = missing ? ["broken"] : automatic ? ["c"] : ["a","b"]
        let cues: [Object] = automatic ? [["id":"a", "play_through":5], ["id":"c", "enter_after":1]]
          : missing ? [] : [["id":"a", "enter_after":0.5], ["id":"b", "exit_before":8]]
        args = ["ids": ids, "notebook":"New music", "reason":"A new route", "queue_action":"replace",
                "mix_intents":cues,
                "timing":automatic ? "now" : "queued", "set_plan":automatic ? "Then garage" : "Try dub next",
                "handovers": ids.map { ["id":$0, "style":"fade"] },
                "introductions": ids.map { ["id":$0,"text":"I love those drums."] }]
      }
      let item: Object = ["type":"function_call", "call_id":UUID().uuidString, "name":name,
                          "arguments":try Director.json(args)]
      return (try JSONSerialization.data(withJSONObject: ["output":[item]]),
              HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let station = Station(defaults: defaults, output: output, directorFactory: { director })
    station.catalog = Catalog(songs)
    station.send("Start a station")
    try await waitFor {
      station.working && station.audio.playing && station.audio.head.song?.id == "a"
        && station.audio.upcoming.first?.id == "b" && !station.audio.preparing && !fixture.blocks.isEmpty
    }
    station.toggle()
    try await waitFor { !station.audio.playing }
    #expect(station.audio.head.position >= 0.5)
    #expect(station.audio.upcoming.first?.mixIntent.exitBefore == 8)
    gate.continuation.yield(())
    try await waitFor { !station.working && station.audio.upcoming.first?.id == "c" }
    #expect(!station.audio.playing && station.audio.head.song?.id == "a")
    #expect(station.audio.head.song?.mixIntent.playThrough == 5)
    #expect(station.audio.upcoming.first?.mixIntent.enterAfter == 1)
    #expect(station.setPlan == "Then garage")
    #expect(Station(defaults: defaults, directorFactory: { director }).setPlan == "Then garage")
    station.send("New direction")
    try await waitFor { !station.working && station.issue != nil }
    #expect(station.audio.upcoming.first?.id == "c" && station.setPlan == "Then garage")
    let paused = station.audio.head
    station.newChat()
    try await waitFor { station.audio.upcoming.isEmpty }
    #expect(station.audio.head.incoming == nil && station.audio.head.song?.mixIntent == MixIntent())
    #expect(station.audio.head.playID == paused.playID && station.audio.head.position == paused.position)
    #expect(!station.audio.playing && station.setPlan.isEmpty && !station.conversations.playback.entries.isEmpty)
    station.resetSession()
    #expect(station.setPlan.isEmpty && station.conversations.playback.entries.isEmpty)
  }

  @Test @MainActor func djCanVisitDuringPlaybackAndAnswerWithoutChangingDecks() async throws {
    let suite = "radio-chat-decks-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.set(true, forKey: "folderMode")
    defaults.set(true, forKey: "speakIntroductions")
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".caf")
    defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: file) }
    // The default 8.5s fixture starts inside the automatic 12s mix window.
    // Leave a real solo passage for research even when UI tests run concurrently.
    _ = try musicFixture(at: file, blocks: 360)
    let library = Catalog(["a","b","c"].map { Song(id: $0, title: "Song " + $0, url: file) })
    let fixture = RouteFixture([RouteFixture.local])
    let output = fixture.output()
    defer { output.setPlaying(false) }
    var clock = ContinuousClock.now
    var visits = 0
    var director = Director(provider: .openAI, model: "fixture", key: "test", web: false)
    director.transport = { request in
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let input = try #require(body["input"] as? [Object])
      let text = try #require(input.first?["content"] as? String)
      let context = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
      let trigger = try #require(context["trigger"] as? String)
      let latest = (context["listener_messages_oldest_first"] as? [String])?.last
      let block: Object
      if trigger == "scheduled visit" {
        #expect(context["purpose"] as? String == "Check chords")
        visits += 1
        let response: Object = ["notebook":"Checked the chords \(visits)",
          "check_back":["seconds":2, "purpose":"Check chords", "suggested_requests": 4] as Object]
        block = ["type":"function_call", "call_id":"visit", "name":"reply",
                 "arguments":try Director.json(response)]
      } else if latest == "Who recorded this?" {
        block = ["type":"message", "content":[["type":"output_text", "text":"A trio."]]]
      } else {
        #expect(trigger == "listener direction")
        let args: Object = input.count == 1 ? [:] :
          ["ids":["a","b","c"],"check_back":["seconds":30,"purpose":"Check chords", "suggested_requests": 3] as Object]
        block = ["type":"function_call", "call_id":UUID().uuidString,
                 "name":input.count == 1 ? "list_tracks" : "choose_tracks", "arguments":try Director.json(args)]
      }
      return (try JSONSerialization.data(withJSONObject: ["output":[block]]),
              HTTPURLResponse(url:request.url!, statusCode:200, httpVersion:nil, headerFields:nil)!)
    }
    let station = Station(defaults: defaults, output: output, now: { clock }, directorFactory: { director })
    station.catalog = library
    station.send("Start radio")
    try await waitFor { station.audio.playing && station.audio.upcoming.count == 2 && !station.working }
    let play = station.audio.head.playID
    #expect(station.lines.count == 1 && station.notes.isEmpty && station.introduction == nil)
    station.toggle()
    try await waitFor { !station.audio.playing }
    clock = clock.advanced(by: .seconds(40))
    output.onChange?(station.audio)
    #expect(!station.working && station.notes.isEmpty)
    #expect(station.researchBudget.question?.suggested == 3)
    station.toggle()
    try await waitFor { station.audio.playing }
    output.onChange?(station.audio)
    #expect(!station.working && visits == 0)
    station.send("2 requests")
    try await waitFor { !station.working && station.notes == "Checked the chords 1" }
    #expect(station.researchBudget.remaining == 1)
    clock = clock.advanced(by: .seconds(3))
    try await waitFor { !station.working && station.notes == "Checked the chords 2" }
    #expect(station.audio.head.playID == play && station.researchBudget.remaining == 0)
    #expect(station.researchBudget.question?.renewing == true && station.researchBudget.question?.suggested == 4)
    clock = clock.advanced(by: .seconds(3))
    output.onChange?(station.audio)
    #expect(!station.working && visits == 2)
    station.send("no thanks")
    #expect(station.researchBudget.disabled && station.lines.count == 1)
    station.send("Who recorded this?")
    try await waitFor { !station.working && station.lines.last?.text == "A trio." }
    #expect(station.audio.head.playID == play && station.audio.playing)
    #expect(station.audio.upcoming.map(\.id) == ["b","c"])
    #expect(station.issue == nil)
  }

  @Test @MainActor func ongoingResearchWithoutModelSchedulingIsGatedAndContinuesOnTheSameTrack() async throws {
    let suite = "ongoing-research-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.set(true, forKey: "folderMode")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("music.caf")
    // The default 8.5s fixture starts inside the automatic 12s mix window.
    // Leave a real solo passage for research even when UI tests run concurrently.
    _ = try musicFixture(at: file, blocks: 360)
    let library = Catalog(["a","b","c"].map { Song(id: $0, title: "Song " + $0, url: file) },
                          memoryURL: folder.appendingPathComponent("memory.sqlite"))
    let fixture = RouteFixture([RouteFixture.local])
    let output = fixture.output()
    defer { output.setPlaying(false) }
    var clock = ContinuousClock.now
    var visits = 0
    var director = Director(provider: .openAI, model: "fixture", key: "test", web: false)
    director.transport = { request in
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let turns = try #require(body["input"] as? [Object])
      let input = try #require(turns.first?["content"] as? String)
      let context = try #require(try JSONSerialization.jsonObject(with: Data(input.utf8)) as? Object)
      let trigger = try #require(context["trigger"] as? String)
      func call(_ name: String, _ args: Object) throws -> Object {
        ["type": "function_call", "call_id": UUID().uuidString, "name": name, "arguments": try Director.json(args)]
      }
      let blocks: [Object]
      if trigger == "scheduled visit" {
        visits += 1
        #expect((body["instructions"] as? String)?.contains("ongoing job") == true)
        #expect(context["research_requests_left"] as? Int == 4 - visits)
        if visits == 1 {
          blocks = try [
            call("save_note", ["key":"Piano", "text":"A piano break", "track_ids":["a"], "source":"DJ"]),
            call("connect_tracks", ["pairs":[["from":"b", "to":"c", "reason":"Matching chords"]]]),
            call("reply", ["activity":"Found a piano break in Song a.", "set_plan":"Bring back the piano."])]
        } else {
          #expect(context["last_research_update"] as? String == "Found a piano break in Song a.")
          #expect(context["set_plan"] as? String == "Bring back the piano.")
          blocks = try [call("reply", ["caught_up":true, "activity":"The next two tracks are covered."])]
        }
      } else if turns.count == 1 {
        blocks = try [call("list_tracks", [:])]
      } else {
        blocks = try [call("choose_tracks", ["ids":["a","b","c"], "activity":"Opening with piano."])]
      }
      return (try JSONSerialization.data(withJSONObject: ["output":blocks]),
              HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let station = Station(defaults: defaults, output: output, now: { clock }, directorFactory: { director })
    station.catalog = library
    station.send("Play something with piano")
    try await waitFor { station.audio.playing && station.researchBudget.question != nil }
    let first = try #require(station.researchBudget.question)
    let play = station.audio.head.playID
    #expect(station.work.history.first?.update == "Opening with piano.")
    #expect(station.work.history.first?.replies == 2)
    #expect(first.suggested == 8 && !first.renewing)
    clock = clock.advanced(by: .seconds(150))
    output.onChange?(station.audio)
    #expect(visits == 0 && station.researchBudget.question?.id == first.id)
    station.send("no thanks")
    output.onChange?(station.audio)
    #expect(station.researchBudget.disabled && station.researchBudget.question == nil && visits == 0)
    station.resumeResearch()
    output.onChange?(station.audio)
    #expect(station.researchBudget.question != nil && visits == 0)
    station.answerResearch(first.id, count: 100)
    #expect(station.researchBudget.remaining == 0)
    station.send("3 requests")
    let solo = station.audio
    var blending = solo
    blending.head.mix = "Beat mix"
    output.onChange?(blending)
    #expect(!station.working && station.researchBudget.remaining == 3)
    output.onChange?(solo)
    try await waitFor { !station.working && visits == 1 }
    let record = try #require(station.work.history.first)
    #expect(record.kind == .research && record.receipts.count == 2 && record.tracks.isEmpty)
    #expect(record.receipts.contains { $0.contains("Piano") })
    #expect(station.researchBudget.remaining == 2)
    station.toggle()
    try await waitFor { !station.audio.playing }
    clock = clock.advanced(by: .seconds(65))
    output.onChange?(station.audio)
    #expect(visits == 1)
    station.toggle()
    try await waitFor { !station.working && visits == 2 }
    clock = clock.advanced(by: .seconds(180))
    output.onChange?(station.audio)
    #expect(station.work.caughtUp && station.researchBudget.remaining == 1 && !station.working)
    #expect(station.lines.count == 1 && station.audio.head.playID == play)
    #expect(station.audio.upcoming.map(\.id) == ["b","c"])
    let restored = DJWorkLog(defaults)
    #expect(restored.history.count == 3 && restored.history[1].receipts.count == 2)
    station.stopResearch()
    #expect(station.researchBudget.disabled && station.researchBudget.remaining == 0)
    station.resetSession()
    #expect(DJWorkLog(defaults).history.isEmpty)
  }
}

extension RadioOutputTests {
  @Test @MainActor func auditionCanReviseTheQueuedPairWithoutReplacingEitherDeck() async throws {
    let audio = try musicFixture(at: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf"), blocks: 360)
    let output = RouteFixture([RouteFixture.local]).output()
    defer { output.setPlaying(false); try? FileManager.default.removeItem(at: audio.url) }
    var state = OutputState()
    output.onChange = { state = $0 }
    let incoming = Song(id: "next", title: "Next", url: audio.url)
    output.enqueue([audio, incoming], replace: true)
    try await waitFor { state.head.song?.id == audio.id && !state.preparing && state.upcoming.first?.id == incoming.id }
    let origin = try #require(state.head.playID)
    func take(_ bass: Double) -> TransitionTake {
      TransitionTake(from: audio.id, to: incoming.id, analysed: false,
        mix: ScheduledMix(exit: 10, overlap: .init(delay:0, entry:1, rate:1, seconds:4, matched:true, bassIn:bass)))
    }
    output.useAuditions([take(0.83)], origin: origin)
    try await waitFor { state.head.schedule?.overlap.bassIn == 0.83 }
    output.useAuditions([take(0.63)], origin: UUID())
    output.seek(to: 2, trackID: audio.id, token: UUID())
    try await waitFor { state.head.position == 2 }
    #expect(state.head.schedule?.overlap.bassIn == 0.83)
    #expect(state.head.playID == origin && state.upcoming.map(\.id) == [incoming.id] && !state.playing)
    output.seek(to: 15, trackID: audio.id, token: UUID())
    try await waitFor { state.head.position == 15 }
    #expect(state.head.schedule == nil)
  }
}


extension RadioOutputTests {
  @Test @MainActor func cancelOrQuitBeforePlayLeavesNoRecording() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:dir) }
    let output = RouteFixture([RouteFixture.local]).output()
    let mix = StationRecording(output.recorder)
    mix.toggle(in:dir)
    try #require(mix.armed && mix.active != nil)
    #expect(mix.duration == 0 && mix.receipt == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath:dir.path).isEmpty)
    mix.toggle(in:dir)
    try await waitFor { mix.active == nil }
    #expect(!mix.armed && !mix.saving && mix.receipt == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath:dir.path).isEmpty)
    mix.toggle(in:dir)
    try #require(mix.armed)
    mix.finishBeforeQuit()
    #expect(try FileManager.default.contentsOfDirectory(atPath:dir.path).isEmpty)
  }

  @Test(arguments:[false,true]) @MainActor func armBeforePlayKeepsAllPresentedAudioAcrossPause(loaded:Bool) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:dir) }
    let song = try musicFixture(at:dir.appendingPathComponent("tone.caf"),blocks:24)
    let hardware = RouteFixture([RouteFixture.local])
    let output = hardware.output()
    let mix = StationRecording(output.recorder)
    defer { output.setPlaying(false); mix.finishBeforeQuit() }
    var state = OutputState()
    output.onChange = { state = $0 }
    if loaded {
      output.enqueue([song],replace:true,start:false)
      try await waitFor { state.head.song != nil && !state.playing }
    }
    mix.toggle(in:dir)
    let url = try #require(mix.active)
    try await Task.sleep(for:.milliseconds(130))
    #expect(mix.armed && !state.playing && mix.duration == 0 && hardware.blocks.isEmpty)
    #expect(!FileManager.default.fileExists(atPath:url.path))
    if loaded { output.setPlaying(true) }
    else { output.enqueue([song],replace:true,start:true) }
    try await waitFor { !mix.armed && mix.duration > 0 && state.playing }
    output.setPlaying(false)
    try await waitFor { !state.playing }
    try await Task.sleep(for:.milliseconds(80))
    let paused = mix.duration
    try await Task.sleep(for:.milliseconds(130))
    #expect(mix.duration == paused && mix.active == url && !mix.armed)
    output.setPlaying(true)
    try await waitFor { !state.playing && state.head.song == nil && mix.duration > paused }
    mix.toggle(in:dir)
    try await waitFor { mix.receipt != nil }
    #expect(mix.receipt?.url == url && mix.receipt?.error == nil)
    let wav = try AVAudioFile(forReading:url)
    let sent = hardware.blocks.reduce(0) { $0 + Int($1.1.frameLength) }
    let expected = Int64((Double(sent)*44100/48000).rounded())
    #expect(sent == 24*4096 && abs(wav.length - expected) <= 2)
    let first = try #require(AVAudioPCMBuffer(pcmFormat:wav.processingFormat,frameCapacity:2048))
    try wav.read(into:first)
    let left = try #require(first.floatChannelData?[0])
    #expect(UnsafeBufferPointer(start:left,count:Int(first.frameLength)).contains { abs($0) > 0.02 })
    print("Pre-armed recording · loaded \(loaded) · \(sent) presented frames · \(wav.length) WAV frames")
  }

  @Test @MainActor func stopDuringFirstWriteSavesTheBufferAndProtectsExistingFiles() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:dir) }
    let output = RouteFixture([RouteFixture.local]).output()
    let mix = StationRecording(output.recorder)
    defer { mix.finishBeforeQuit() }
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48_000,channels:2))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4096))
    pcm.frameLength = 4096
    let channels = try #require(pcm.floatChannelData)
    for i in 0..<4096 { channels[0][i] = 0.1; channels[1][i] = -0.1 }
    mix.toggle(in:dir)
    let first = try #require(mix.active)
    output.recorder.append(pcm)
    mix.toggle(in:dir)
    try await waitFor { mix.receipt != nil }
    #expect(mix.receipt?.url == first && mix.receipt?.error == nil)
    #expect(try AVAudioFile(forReading:first).length > 3700)

    mix.toggle(in:dir)
    let reserved = try #require(mix.active)
    let existing = Data("existing file".utf8)
    try existing.write(to:reserved,options:.withoutOverwriting)
    output.recorder.append(pcm)
    try await waitFor { mix.receipt?.error != nil }
    #expect(mix.active == nil && mix.receipt?.url == nil && !mix.armed)
    #expect(try Data(contentsOf:reserved) == existing)
  }
}
