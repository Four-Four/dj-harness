import AVFoundation
import AudioToolbox
import RadioBackend

struct OutputState {
  var head = Playhead()
  var upcoming: [Song] = []
  var playing = false
  var preparing = false
  var immediateTarget: String?
  var message: String?
  var failedTrack: String?
  var lastSeek: UUID?
  var passageOrigin: PassageOrigin?
  var coverage = PerformanceCoverage()
  var routeStatus = RadioOutputStatus.idle
  var playbackRoute: RadioOutputRoute?
  var mixPoints = MixPointStatus.idle
}

final class Output {
  private let worker = DispatchQueue(label: "Dialtone.audio.producer", qos: .userInitiated)
  private let preparation = DispatchQueue(label: "Dialtone.audio.prepare", qos: .userInitiated)
  private let bus = MixBus()
  let recorder = RadioMixRecorder()
  let performanceLog = PerformanceLog()
  private var recentMix: RecentMix?
  func setRecentMix(_ mix: RecentMix) { worker.async { self.recentMix = mix } }
  private let format = AVAudioFormat(standardFormatWithSampleRate: MixDeck.hz, channels: 2)!
  private var graph: (any RadioPlaybackOutput)?
  private var monitor: DispatchSourceTimer?
  private var route = ""
  private var target: RadioOutputRoute?
  private var failedPreference: RadioOutputRoute?
  private let devices: () -> [AudioOutputDevice]
  private let openOutput: (RadioOutputRoute, Float) throws -> any RadioPlaybackOutput
  private var routeStatus = RadioOutputStatus.idle
  private var deviceWatch: RadioDeviceObservation?
  private let routeCheck = DispatchQueue(label: "Dialtone.route.check", qos: .utility)
  private var lastRouteCheck = ContinuousClock.now
  private var checkingRoute = false
  private var retryRoute: DispatchWorkItem?
  private var retryCount = 0
  private var lastRouteFailure: String?
  private var firstPlaybackTimeout: DispatchWorkItem?

  init(devices: @escaping () -> [AudioOutputDevice] = AudioDeviceCatalog.playbackDevices,
       openOutput: @escaping (RadioOutputRoute, Float) throws -> any RadioPlaybackOutput = Output.openDevice) {
    self.devices = devices
    self.openOutput = openOutput
    rack.report = { [weak self] text in DispatchQueue.main.async { self?.onPerformance?(text) } }
    deviceWatch = RadioDeviceObservation(queue: worker) { [weak self] restarted in
      self?.devicesChanged(serviceRestarted: restarted)
    }
  }

  private func resolveRoute() -> RadioOutputRoute? {
    let available = devices()
    if let failedPreference, RadioOutputRoute.resolve(route, in: available) != failedPreference {
      self.failedPreference = nil
    }
    return RadioOutputRoute.resolve(route, in: available, avoiding: failedPreference)
  }

  func devicesChanged(serviceRestarted: Bool = false) {
    refreshOutput(forceRebuild: serviceRestarted)
  }

  func macUsesAirPlay() -> Bool {
    devices().contains { $0.isSystemDefault && $0.isAirPlay }
  }

  func systemDidWake() {
    refreshOutput(forceRebuild: true)
  }

  private func refreshOutput(forceRebuild: Bool) {
    worker.async {
      if forceRebuild { self.failedPreference = nil }
      let next = self.resolveRoute()
      let canRetry: Bool
      if case .failed = self.routeStatus { canRetry = next != nil } else { canRetry = false }
      if forceRebuild || next != self.target || canRetry {
        self.cancelRouteRetry()
        self.target = next
        self.rebuild()
      }
    }
  }
  private var volume: Float = 0.8
  private var ticket = UUID(), graphID = UUID()
  private var wantPlay = false, skip = false
  private var immediateTarget: String?
  private var startOnReady: String?
  private var pending: [Song] = []
  private var loading: Song?
  private struct Scheduled {
    let pcm: AVAudioPCMBuffer
    let head: Playhead
    let deck: MixDeck
    let mixedDeck: MixDeck?
    var events: [String] = []
    var chat: [MixChat.Cue] = []
    var score: DeckPassage?
    var references = [PlaybackReference]()
    var pair: RecentMix.PairStart?
    var capture: DeckCapture?
    var delayMoves: [StudioMove] = []
  }
  private var buffers: [Scheduled] = []
  private var lastPresentation = ContinuousClock.now
  private var lastSeek: UUID?
  private var passageGeneration = UUID()
  private var audible = Playhead()
  private var problem: String?
  private var failedTrack: String?
  private var mixPointsEnabled: Bool { bus.mixPointsEnabled }
  private var placementTask: Task<Void, Never>?
  private var placementID: UUID?
  private weak var placementSource: MixDeck?
  private weak var placementDestination: MixDeck?
  private var placementStatus = MixPointStatus.idle
  private var auditions: [String: TransitionTake] = [:]
  private var armedPair: PlaybackReference?
  private var opening: OpeningReservation?
  private var heldOpening: OpeningReservation? { opening?.released == true ? nil : opening }

  // A stale turn must never release a replay of the same track.
  func finishOpening(_ play: UUID) {
    worker.async {
      guard self.heldOpening?.play == play else { return }
      self.releaseOpening()
      self.publish()
    }
  }

  private func releaseOpening() {
    guard let hold = heldOpening else { return }
    // A quick reply can beat the file loader. Preserve the same automatic
    // cue window until the planner has taken its snapshot in either order.
    if bus.queued == nil {
      opening?.released = true
      return
    }
    opening = nil
    if let backup = hold.backup, let lead = bus.current, lead.playID == hold.play,
       bus.queued?.song.id == hold.next, backup.exit >= lead.position,
       !reserved, bus.plan == nil {
      bus.scheduledPoints = backup
      placementStatus = backup.status
    }
  }

  // The listener can keep the queue intact while the DJ revises a future mix.
  func useAuditions(_ takes: [TransitionTake], origin: UUID?) {
    worker.async {
      guard self.bus.current?.playID == origin else {
        self.rack.log("Rejected audition · lead changed")
        return
      }
      self.reconcileAuditions(takes)
      self.publish()
    }
  }

  private func reconcileAuditions(_ takes: [TransitionTake]) {
    guard !takes.isEmpty || !auditions.isEmpty else { return }
    let order = [bus.current?.song].compactMap { $0 } + future()
    var kept: [String: TransitionTake] = [:]
    for (a, b) in zip(order, order.dropFirst()) {
      guard rack.waiting[a.id] == nil, rack.playing?.score.order.dropLast().contains(a.id) != true else { continue }
      let proposed = takes.first { $0.fits(a, b, enabled: mixPointsEnabled) }
      guard let take = proposed ?? auditions[b.id], take.fits(a, b, enabled: mixPointsEnabled) else { continue }
      if let out = bus.current, out.song.id == a.id {
        guard bus.plan == nil, take.mix.exit >= out.position else { continue }
        if proposed != nil { clearMixPoints() }
      }
      kept[b.id] = take
    }
    for take in takes {
      let p = take.mix.overlap
      let label = p.arrangement.rawValue + (p.loop == nil ? "" : " + loop")
        + p.fx.map { " · " + $0.summary }.joined()
      if let scheduled = kept[take.to], scheduled.from == take.from && scheduled.mix.exit == take.mix.exit {
        rack.log("Scheduled \(label) · cue \(radioTime(take.mix.exit))")
      } else {
        rack.log("Rejected \(label) · cue passed, transition active, order or timing changed")
      }
    }
    auditions = kept
  }

  func setMixPoints(_ enabled: Bool) {
    worker.async {
      if enabled != self.bus.mixPointsEnabled {
        self.opening = nil
        self.auditions.removeAll()
        self.passageGeneration = UUID()
        self.rack.clear("mix points changed")
        if !enabled { self.recentMix?.clear() }
        self.clearMixPoints()
      }
      self.bus.mixPointsEnabled = enabled
      self.publish()
    }
  }

  private var placementLimit: Double?
  private var incomingCue: Double? {
    guard !rack.waiting.isEmpty, let next = bus.queued else { return nil }
    return rack.waiting[next.song.id]?.score.first.cue
  }

  private func clearMixPoints() {
    opening?.backup = nil
    armedPair = nil
    placementLimit = nil
    placementTask?.cancel()
    placementTask = nil
    placementID = nil
    placementSource = nil
    placementDestination = nil
    placementStatus = .idle
    bus.scheduledPoints = nil
  }

  private func refreshMixPoints() {
    if let hold = opening {
      let next = bus.queued?.song.id ?? loading?.id ?? pending.first?.id
      if bus.current?.playID != hold.play || next != hold.next || reserved ||
          bus.plan != nil || auditions[hold.next] != nil {
        opening = nil
      }
    }
    guard !reserved else { return }
    guard bus.plan == nil, let out = bus.current, let inc = bus.queued else {
      if bus.plan != nil, let id = bus.queued?.song.id { auditions[id] = nil }
      if placementID != nil { clearMixPoints() }
      return
    }
    let limit = incomingCue
    guard placementSource !== out || placementDestination !== inc || limit != placementLimit else {
      if case .ready = placementStatus, bus.scheduledPoints == nil { placementStatus = .endBlend }
      return
    }
    clearMixPoints()
    placementLimit = limit
    if let take = auditions[inc.song.id] {
      if take.fits(out.song, inc.song, enabled: mixPointsEnabled), take.mix.exit >= out.position,
         take.mix.overlap.releases(by:limit) {
        placementID = UUID()
        placementSource = out
        placementDestination = inc
        armedPair = take.reference
        bus.scheduledPoints = take.mix
        placementStatus = take.mix.status
        return
      }
      auditions[inc.song.id] = nil
    }
    guard inc.song.handover == .automatic else { return }
    let id = UUID()
    placementID = id
    placementSource = out
    placementDestination = inc
    placementStatus = .searching
    let source = out.preparation, destination = inc.preparation, incomingID = inc.song.id
    let enabled = mixPointsEnabled
    let bounds = enabled ? out.song.mixIntent.window(into: inc.song.mixIntent) : .init()
    let window = RadioMixPlacement.Window(
      earliestExit:max(bounds.earliestExit, opening?.earliestBackup ?? 0),latestFinish:bounds.latestFinish,
      earliestEntry:bounds.earliestEntry,latestArrival:min(bounds.latestArrival,limit ?? .infinity),
      preferredBars:bounds.preferredBars)
    if opening?.released == true { opening = nil }
    let soloStart = bus.soloStart
    let first = TimingSource(out), next = TimingSource(inc)
    let fallback = bus.fallbackStart(from: out, to: inc)
    placementTask = Task.detached(priority: .utility) { [weak self] in
      guard let self else { return }
      let a = enabled ? try? await source.prepared() : nil
      let b = enabled ? try? await destination.prepared() : nil
      // Read the playhead again after cold analysis and after verification.
      // A skip, queue edit or new direction invalidates both tasks together.
      for _ in 0..<2 {
        guard !Task.isCancelled, let position = self.worker.sync(execute: {
          self.placementID == id ? self.bus.current?.position : nil
        }) else { return }
        let scheduled: ScheduledMix
        if let a, let b, let points = try? RadioMixPlacement.choose(from:a,position:position,
          soloStart:soloStart,to:b,id:incomingID,window:window) {
          scheduled = ScheduledMix(points)
        } else {
          // Preflight the short grid handover too. Manual skips and exhausted
          // deadlines retain their immediate, bounded path in MixBus.
          guard fallback > position else { break }
          let p = Overlap.plan(from:first,to:next,position:fallback,window:window)
          guard p.matched else { break }
          scheduled = ScheduledMix(exit:fallback,overlap:p)
        }
        guard var checked = try? scheduled.verified(from:first,to:next,position:position,window:window,
          requested:enabled ? first.song.mixIntent.arrangement : nil), checked.overlap.releases(by:limit) else { break }
        if enabled { checked.overlap.fx = first.song.mixIntent.fx }
        let finished = self.worker.sync {
          guard self.placementID == id, self.bus.plan == nil, let deck = self.bus.current else { return true }
          guard checked.exit >= deck.position, checked.exit >= window.earliestExit else { return false }
          if self.opening != nil {
            self.opening?.backup = checked
          } else {
            self.bus.scheduledPoints = checked
            self.placementStatus = checked.status
          }
          self.publish()
          return true
        }
        if finished { return }
      }
      self.worker.sync {
        guard self.placementID == id else { return }
        self.placementStatus = .endBlend
        self.publish()
      }
    }
  }
  var onChange: ((OutputState) -> Void)?
  var onPlayed: ((UUID, Song, Date) -> Void)?


  func enqueue(_ songs: [Song], replace: Bool, start: Bool = false, mixNowFrom: String? = nil,
               prepared: MixDeck? = nil, protectMix: Bool = false,
               intents: [String: MixIntent] = [:], origin: UUID? = nil,
               auditions: [TransitionTake] = [], passages: [PassagePlayer] = [],
               passageOrigin: PassageOrigin? = nil, clearDirections: Bool = false,
               openFromPause: Bool = false, reserveOpening: Bool = false,
               openingDone: (@MainActor @Sendable () -> Void)? = nil) {
    worker.async {
      // Publish the new deck identity before the model can arm a successor.
      defer { if let openingDone { DispatchQueue.main.async { openingDone() } } }
      if openingDone != nil && !openFromPause {
        guard self.bus.current == nil, self.loading == nil, !self.wantPlay,
              self.lastSeek == passageOrigin?.seek else { return }
      }
      if openFromPause {
        // Compare with the presented play. The producer may already have
        // rendered a different lead into the paused output buffers.
        let presented = self.buffers.first?.head.playID ?? self.bus.current?.playID
        guard !self.wantPlay, start, replace, let origin, origin == presented,
              passageOrigin?.seek == self.lastSeek, passageOrigin?.generation == self.passageGeneration,
              let prepared, prepared.song.id == songs.first?.id else {
          self.problem = "Playback changed while the new set was being prepared. The decks were left alone."
          self.publish()
          return
        }
        guard self.startPrepared(prepared) else { self.publish(); return }
        self.ticket = UUID()
        self.loading = nil
        self.clearMixPoints()
        self.auditions.removeAll()
      }
      let protectedBlend = protectMix && (self.bus.plan != nil || self.rack.playing != nil)
      let switchFrom = openFromPause || protectedBlend ? nil : mixNowFrom
      if clearDirections || openFromPause || switchFrom != nil {
        self.opening = nil
        if clearDirections { self.passageGeneration = UUID() }
        self.rack.clear(clearDirections ? "station reset" : "immediate change")
        self.interruptPassage("listener request",requeue:false)
      }
      if clearDirections {
        // Keep the live decks and any overlap already being rendered. The
        // next choice should inherit no exit deadline from the old chat.
        self.bus.current?.updateIntent(MixIntent())
        self.bus.queued?.updateIntent(MixIntent())
        self.clearMixPoints()
        self.auditions.removeAll()
      }
      let samePerformance = openFromPause || self.bus.current?.playID == origin
      // The producer may be ahead of the UI. Never redirect an in-flight blend or
      // apply a delayed reply to a different performance of the same track.
      if self.mixPointsEnabled, !intents.isEmpty, self.bus.current?.playID == origin {
        if let hold = self.opening, let lead = self.bus.current,
           intents[lead.song.id] != nil || intents[hold.next] != nil {
          // An explicit exit deadline can be earlier than the standby mix.
          self.opening = nil
          self.clearMixPoints()
        }
        // An explicit change can target a later exit, even before the file opens.
        for song in self.order() {
          guard let intent = intents[song.id] else { continue }
          if intent.arrangement != song.mixIntent.arrangement || intent.fx != song.mixIntent.fx {
            self.auditions = self.auditions.filter { $0.value.from != song.id }
          }
        }
        if self.bus.plan == nil, self.rack.playing == nil {
          for deck in [self.bus.current, self.bus.queued].compactMap({ $0 }) {
            if var intent = intents[deck.song.id], deck.song.mixIntent != intent {
              if deck === self.bus.current, let deadline = intent.exitBefore, deadline <= deck.position {
                // The renderer advanced while the model was choosing. Never turn
                // that delayed decision into an unintended immediate skip.
                intent.exitBefore = nil
              }
              deck.updateIntent(intent)
              self.clearMixPoints()
            }
          }
        }
        if let id = self.loading?.id, let intent = intents[id] { self.loading?.mixIntent = intent }
        for i in self.pending.indices {
          if let intent = intents[self.pending[i].id] { self.pending[i].mixIntent = intent }
        }
      }
      let first = songs.first?.id
      // Rendering may already have started the incoming deck even when the
      // audible playhead still shows a solo. A director cannot shorten it.
      let fromPause =
        !self.wantPlay && start && switchFrom != nil
        && (self.buffers.first?.head.song?.id ?? self.bus.current?.song.id) == switchFrom
      if replace {
        self.skip = false
        self.immediateTarget = nil
        self.startOnReady = nil
        self.pending = []
        // Keep the prepared first choice, including a file already opening.
        if first == nil || self.loading?.id != first {
          self.ticket = UUID()
          self.loading = nil
        }
        if self.bus.plan == nil && self.bus.queued?.song.id != first { self.bus.queued = nil }
        if let prepared, self.bus.plan == nil, prepared.song.id == first,
           self.bus.current?.song.id != first, self.bus.queued == nil, self.loading == nil {
          if self.bus.current == nil {
            if self.mixPointsEnabled {
              do { try prepared.startAtRequestedEntry() }
              catch { self.problem = error.localizedDescription }
            }
            self.bus.current = prepared
          }
          else { self.bus.queued = prepared }
        }
        if let choice = songs.first, self.bus.plan == nil {
          if self.loading?.id == choice.id { self.loading = choice }
          if let deck = self.bus.queued, deck.song.id == choice.id {
            if deck.song.mixIntent != choice.mixIntent { self.clearMixPoints() }
            deck.updateSelection(choice)
            if choice.handover != .automatic { self.clearMixPoints() }
          }
        }
      }
      if fromPause {
        self.immediateTarget = first
        self.startOnReady = first
      } else if let switchFrom, self.bus.current?.song.id == switchFrom, let first,
        first != switchFrom
      {
        if self.bus.plan == nil || self.bus.queued?.song.id != first {
          self.immediateTarget = first
          self.bus.finishSoon()
        }
      }
      var ids = Set(self.future().map(\.id))
      if let id = self.bus.current?.song.id { ids.insert(id) }
      self.pending += songs.filter { ids.insert($0.id).inserted }
      if reserveOpening, let prepared, self.bus.current === prepared, songs.count == 2,
         passages.isEmpty, self.mixPointsEnabled {
        self.opening = OpeningReservation(lead:prepared,next:songs[1])
      }
      if !samePerformance && !auditions.isEmpty {
        self.rack.log("Rejected audition · the lead changed while the DJ was choosing")
      }
      self.reconcileAuditions(samePerformance ? auditions : [])
      if !self.rack.waiting.isEmpty || !passages.isEmpty {
        let busy = self.bus.plan != nil || self.rack.playing != nil
        let order = self.order()
        let live = self.bus.passageStart
        self.rack.reconcile(order,current:self.bus.current,busy:busy,live:live)
        // Check predecessors before successors even if use_passages was reversed.
        let sorted = passages.sorted { a,b in
          let i = order.firstIndex { $0.id == a.score.first.song.id } ?? order.count
          let j = order.firstIndex { $0.id == b.score.first.song.id } ?? order.count
          return i < j
        }
        if !sorted.isEmpty {
          do {
            // A freshly opened first record belongs to this very selection.
            let startID = self.bus.current === prepared && prepared != nil ? prepared?.playID : origin
            for run in sorted {
              if let reason = self.blocked(run.score,origin:startID,expected:passageOrigin) {
                throw PlayerIssue(run.score.name + " · " + reason)
              }
            }
            try self.rack.armBatch(sorted,order:order,current:self.bus.current,busy:busy,live:live)
          } catch { self.rack.log("Rejected · " + error.localizedDescription) }
        }
        if self.reserved { self.clearMixPoints() }
      }
      if !auditions.isEmpty { self.refreshMixPoints() }
      if openFromPause {
        // Reject late edits for the old programme after the new scores arm.
        self.passageGeneration = UUID()
      } else if fromPause, let deck = self.bus.queued, deck.song.id == first {
        self.startPrepared(deck)
      } else if start && !fromPause {
        self.requestPlayback()
      }
      self.prepareNext()
      self.pump()
      self.publish()
    }
  }
  func setPlaying(_ yes: Bool) {
    worker.async {
      if yes {
        self.requestPlayback()
        self.prepareNext()
        self.pump()
      } else {
        self.wantPlay = false
        self.cancelRouteRetry()
        self.cancelPlaybackTimeout()
        self.routeStatus = .idle
        self.startOnReady = nil
        self.immediateTarget = nil
        self.pauseOutput()
      }
      self.publish()
    }
  }
  func next() {
    worker.async {
      self.opening = nil
      self.passageGeneration = UUID()
      self.rack.clear("skip")
      self.interruptPassage("skip",requeue:true)
      self.prepareNext()
      self.skip = self.bus.plan == nil && self.bus.current != nil
      self.pump()
    }
  }
  func seek(to seconds: Double, trackID: String, token: UUID) {
    worker.async {
      self.lastSeek = token
      defer { self.publish() }
      guard let deck = self.buffers.first?.deck ?? self.bus.current, deck.song.id == trackID else {
        return
      }
      self.rack.clear("seek")
      self.opening = nil
      self.interruptPassage("seek",requeue:true)
      // A two-deck take can still fit after a seek. Recheck its cue in prepareNext.
      let rate = self.buffers.first?.head.rate ?? deck.speed
      let handoverRendered = self.bus.current != nil && self.bus.current !== deck
      do {
        let displaced = try self.bus.seek(to: seconds, on: deck, rate: rate)
        self.clearMixPoints()
        if handoverRendered {
          self.ticket = UUID()
          self.pending = [displaced?.song, self.loading].compactMap { $0 } + self.pending
          self.loading = nil
        }
        self.discardGraph()
        self.recentMix?.interrupt()
        self.buffers.removeAll(keepingCapacity: true)
        self.skip = false
        self.immediateTarget = nil
        self.startOnReady = nil
        self.audible = self.bus.snapshot
        self.prepareNext()
        self.pump()
      } catch { self.problem = error.localizedDescription }
    }
  }
  func setVolume(_ value: Float) {
    worker.async {
      self.volume = value
      do { try self.graph?.setVolume(value) }
      catch { self.routeFailed(error) }
    }
  }
  func setRoute(_ uid: String, reconnect: Bool = false) {
    worker.async {
      // An explicit selection can also retry the same device.
      if !reconnect, self.route == uid, self.failedPreference == nil, case .active = self.routeStatus,
         self.resolveRoute() == self.target { return }
      self.cancelRouteRetry()
      self.route = uid
      self.failedPreference = nil
      self.lastRouteFailure = nil
      self.target = self.resolveRoute()
      self.rebuild()
    }
  }
  func readOutputDetails(_ completion: @escaping (String) -> Void) {
    worker.async { [self] in
      let devices = self.devices()
      let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development"
      let preferred = AudioDeviceCatalog.output(for: route, in: devices)
      let selected = target?.device
      let currentTitle = buffers.first?.head.song?.title ?? bus.current?.song.title ?? "none"
      var lines: [String] = [
        RadioIdentity.title + " build " + name,
        "Output setting: " + (route.isEmpty ? "Follow Mac output" : preferred?.name ?? "Unavailable device"),
        "Playback output: " + (selected?.name ?? "Unavailable"),
        "Mac output: " + (devices.first(where: \.isSystemDefault)?.name ?? "unreported"),
        "Output transport: " + (selected?.transportName ?? "unreported"),
        "Route status: " + String(describing: routeStatus),
        "Play requested: " + (wantPlay ? "yes" : "no"),
        "Current track: " + currentTitle,
        "Track loading: " + (loading?.title ?? "none"),
        "Output buffers held: \(buffers.count)",
        "Station volume: \(Int((volume * 100).rounded()))%",
      ]
      if let graph {
        lines += graph.diagnostics
        lines.append("Media clock: \(graph.frame) frames at 48000 Hz")
        lines.append("End of scheduled audio: \(graph.timeline.nextFrame) frames")
        if let pcm = buffers.first?.pcm, let channels = pcm.floatChannelData {
          var peak: Float = 0
          for c in 0..<Int(pcm.format.channelCount) {
            for value in UnsafeBufferPointer(start: channels[c], count: Int(pcm.frameLength)) { peak = max(peak, abs(value)) }
          }
          lines.append(String(format: "Peak of current stereo mix before volume: %.4f", peak))
        }
      } else { lines.append("Output engine: not open") }
      if let lastRouteFailure { lines.append("Last output error: " + lastRouteFailure) }
      let report = lines.joined(separator: "\n")
      DispatchQueue.main.async { completion(report) }
    }
  }

  private let rack = PassageRack()
  private var setCapture = SetCapture()
  var onSetAudio: ((SetCapture.Batch) -> Void)?
  func newSet(_ generation: Int) {
    worker.async {
      self.setCapture = SetCapture()
      self.setCapture.generation = generation
    }
  }
  var onPerformance: ((String) -> Void)?
  var onMixComment: ((MixChat.Cue) -> Void)?
  private func tailSongs() -> [Song] { [bus.queued?.song, loading].compactMap { $0 } + pending }
  private func future() -> [Song] { (rack.playing?.remaining ?? []) + tailSongs() }
  private func order() -> [Song] { [bus.current?.song].compactMap { $0 } + future() }
  private var reserved: Bool {
    rack.playing != nil || bus.current.map { rack.waiting[$0.song.id] != nil } == true
  }

  // Direct acknowledgement allows a DJ to schedule the next cue before
  // continuing its research. Never wait for the final chat message.
  private func blocked(_ score: DeckPassage, origin: UUID?, expected: PassageOrigin?) -> String? {
    if !mixPointsEnabled { return "Mix points are off." }
    if let expected, expected.seek != lastSeek { return "A seek changed playback. Check deck_status." }
    if let expected, expected.generation != passageGeneration { return "Playback was redirected. Check deck_status." }
    if skip || (immediateTarget != nil && bus.current?.song.id == score.first.song.id) { return "A skip is pending." }
    if let deck = bus.current, deck.song.id == score.first.song.id,
       deck.playID != origin, expected?.plays[deck.song.id] != deck.playID {
      return "The live performance changed. Check deck_status."
    }
    return nil
  }

  private func nextStart() -> Object? {
    guard mixPointsEnabled, !skip, immediateTarget == nil,
          let next = rack.nextStart(bus.passageStart) else { return nil }
    var info = next.info(for:order().first { $0.id == next.id })
    if let hold = heldOpening, let lead = bus.current, lead.playID == hold.play {
      info["opening_reservation"] = hold.info(at:lead.position,rate:lead.speed)
    }
    return info
  }

  private func liveOrigin() -> PassageOrigin {
    var origin = PassageOrigin(seek:lastSeek,generation:passageGeneration)
    if let current = bus.current { origin.plays[current.song.id] = current.playID }
    if let queued = bus.queued { origin.plays[queued.song.id] = queued.playID }
    rack.playing?.includeFuturePlays(in:&origin)
    for scheduled in rack.waiting.values { scheduled.includeFuturePlays(in:&origin) }
    return origin
  }

  func performance(_ action: PassageCommand, seek: UUID?, origin: UUID?,
                   expected: PassageOrigin? = nil, access: PassageAccess? = nil) async -> String {
    await withCheckedContinuation { continuation in
      submit(action,seek:seek,origin:origin,expected:expected,access:access) { continuation.resume(returning:$0) }
    }
  }
  private func submit(_ action: PassageCommand, seek: UUID?, origin: UUID?, expected: PassageOrigin?, access: PassageAccess?, reply: @escaping (String)->Void) {
      worker.async {
        let result: String
        let head = self.buffers.first?.head ?? self.bus.snapshot
        func refresh() {
          if !self.skip, self.immediateTarget == nil { access?.observe(self.liveOrigin()) }
        }
        let expected = access?.snapshot ?? expected
        switch action {
        case .nextStart:
          var next = self.nextStart() ?? [:]
          next["coverage"] = self.rack.coverage(self.bus.passageStart).info
          reply((try? Director.json(next)) ?? "")
          return
        case .validate(let scores):
          do {
            guard self.lastSeek == seek else { throw PlayerIssue("A seek changed playback.") }
            for score in scores {
              if let reason = self.blocked(score,origin:origin,expected:expected) { throw PlayerIssue(reason) }
            }
            try self.rack.validate(scores,live:self.bus.passageStart,order:self.order())
            reply("")
          } catch { reply("Rejected · " + error.localizedDescription) }
          return
        case .status:
          refresh()
          var value: Object = ["is_playing":self.wantPlay,"recent":Array(self.rack.recent.suffix(8)),
            "scheduled":self.rack.waiting.values.map { $0.score.metadata },
            "order":self.order().map(\.id),"presented_seconds":head.position]
          value["next_start"] = self.nextStart()
          value["coverage"] = self.rack.coverage(self.bus.passageStart).info
          value["presented_id"] = head.song?.id
          if head.song != nil { value["lead_deck"] = head.decks?.lead ?? head.leadChannel }
          value["producer_id"] = self.bus.current?.song.id
          value["producer_seconds"] = self.bus.current?.position
          value["rendering"] = self.rack.playing?.score.metadata
          value["render_beat"] = self.rack.playing?.progress
          if let run = self.rack.playing {
            value["rendering_parts"] = try? JSONSerialization.jsonObject(with:JSONEncoder().encode(run.score.draft))
            if let edit = run.revision {
              value["pending_revision"] = edit.replacement.score.name
              value["applies_at_beat"] = Double(edit.frame)/(run.score.beat*MixDeck.hz)
            }
            if let exit = run.release { value["return_to_lead_beat"] = Double(exit.upperBound)/(run.score.beat*MixDeck.hz) }
          }
          value["presented_layers"] = head.layerDetail
          if let monitor = head.decks {
            let signals = monitor.allParts.filter(\.active).compactMap(\.reading)
            if !signals.isEmpty {
              value["presented_signals"] = try? JSONSerialization.jsonObject(with:JSONEncoder().encode(signals))
            }
            if let dub = monitor.busDub {
              value["shared_delay"] = ["feedback":dub.x,"feedback_filter":dub.y,"return_peak":monitor.busPeak]
            }
            let effects = monitor.allParts.compactMap { c -> Object? in
              if c.returnOnly { return ["deck":c.id,"tail_only":true] }
              guard c.active, abs(c.filter)+c.echo+c.reverb > 0.001 || c.trigger != nil || c.dub != nil else { return nil }
              var info: Object = ["deck":c.id,"filter":c.filter,"echo":c.echo,"reverb":c.reverb]
              if let trigger = c.trigger { info["duck_source"] = trigger; info["reduction_db"] = c.reduction }
              if let dub = c.dub { info["feedback"] = dub.x; info["feedback_filter"] = dub.y }
              if c.shared { info["shared"] = true }
              info["key"] = c.sample?.key
              return info
            }
            if !effects.isEmpty { value["presented_fx"] = effects }
            let samples = monitor.allParts.compactMap { c -> Object? in
              guard c.active, let s = c.sample else { return nil }
              return ["deck":c.id,"key":s.key,"name":s.name,"hit":s.number,"total":s.total,
                      "trigger_active":s.playing,"pitch":s.pitch,"reverse":s.reverse,"peak":c.peak]
            }
            if !samples.isEmpty { value["presented_samples"] = samples }
          }
          result = (try? Director.json(value)) ?? "No playback position."
        case .queuedScore(let snapshot):
          guard self.lastSeek == seek, expected == nil || expected?.generation == self.passageGeneration,
                let run = self.rack.waiting.values.first(where:{ $0.score.name == snapshot.name }) else {
            reply("No matching pending passage. Refresh deck_status.")
            return
          }
          snapshot.supply(run.score)
          reply("")
          return
        case .snapshot, .revise, .release:
          do {
            guard self.lastSeek == seek, expected == nil || expected?.generation == self.passageGeneration,
                  self.mixPointsEnabled, !self.skip, self.immediateTarget == nil,
                  let run = self.rack.playing, run.revision == nil, run.release == nil else {
              throw PlayerIssue("Playback changed, an edit is pending or no score is rendering.")
            }
            switch action {
            case .snapshot(let snapshot):
              guard run.score.name == snapshot.name else { throw PlayerIssue("Refresh deck_status for the running passage ID.") }
              snapshot.supply(run.score)
              reply("")
              return
            case .revise(let edit):
              try self.rack.revise(edit,order:self.order())
              result = "Armed revision \(edit.replacement.score.name) at beat \(Int((Double(edit.frame)/(run.score.beat*MixDeck.hz)).rounded()))."
            case .release(let name,let beat,let length):
              try run.endOnLead(name,beat:beat,length:length)
              result = "Armed return to current lead by beat \(beat+length)."
            default: throw PlayerIssue("Unsupported live edit.")
            }
            self.rack.log(result)
          } catch { result = "Rejected · " + error.localizedDescription }
        case .delay(let edit):
          do {
            guard self.lastSeek == seek, expected == nil || expected?.generation == self.passageGeneration, let run = self.rack.playing else {
              throw PlayerIssue("No matching passage after the latest playback change.")
            }
            let beat = try run.shape(edit)
            let target = edit.part.map { "part \($0)" } ?? "shared bus"
            result = String(format:"Delay move on %@ · %@ at render beat %.3f",edit.passage,target,beat)
            self.rack.log(result)
          } catch { result = "Rejected · " + error.localizedDescription }
        case .armBatch(let runs,let additions):
          do {
            guard self.lastSeek == seek else { throw PlayerIssue("A seek changed playback.") }
            for run in runs {
              if let reason = self.blocked(run.score,origin:origin,expected:expected) { throw PlayerIssue(reason) }
            }
            let order = self.order()
            if !additions.isEmpty {
              guard self.wantPlay, let last = order.last, !self.skip, self.immediateTarget == nil,
                    order.count+additions.count <= DJTurn.maxTracks+1,
                    Set((order+additions).map(\.id)).count == order.count+additions.count,
                    let linked = try? PassageStudio.linkedOrder(runs.map(\.score)),
                    linked.suffix(additions.count+1).elementsEqual([last.id]+additions.map(\.id)) else {
                throw PlayerIssue("Append only new leads after the current queue tail. Refresh deck_status.")
              }
            }
            try self.rack.armBatch(runs,order:order+additions,current:self.bus.current,
                                   busy:self.bus.plan != nil || self.rack.playing != nil,live:self.bus.passageStart)
            if !additions.isEmpty {
              self.pending += additions
              self.prepareNext()
            }
            if self.reserved { self.clearMixPoints() }
            refresh()
            result = "Scheduled " + runs.map { $0.score.name }.joined(separator:", ")
          } catch {
            result = "Rejected entire batch · " + error.localizedDescription
            self.rack.log(result)
          }
        case .arm(let run):
          if let reason = self.lastSeek != seek ? "A seek changed playback. Check deck_status." :
              self.blocked(run.score,origin:origin,expected:expected) {
            result = "Rejected · " + reason
            self.rack.log(result)
          } else {
            result = self.rack.arm(run,order:self.order(),current:self.bus.current,
                                   busy:self.bus.plan != nil || self.rack.playing != nil,live:self.bus.passageStart)
            if self.reserved { self.clearMixPoints() }
            if result.hasPrefix("Scheduled") { refresh() }
          }
        case .cancel(let name):
          guard self.lastSeek == seek, expected == nil || expected?.generation == self.passageGeneration else {
            reply("Rejected · playback changed.")
            return
          }
          if let key = self.rack.waiting.first(where:{ $0.value.score.name == name })?.key {
            self.rack.cancel(key,reason:"DJ revision")
            result = "Canceled " + name
          } else { result = "No such waiting passage. A playing passage cannot be recalled." }
        }
        self.publish()
        reply(result)
      }
  }

  private func interruptPassage(_ reason: String, requeue: Bool) {
    guard let run = rack.playing else { return }
    let rest = run.remaining
    rack.playing = nil
    bus.current?.beatLock = nil
    if requeue && !rest.isEmpty {
      pending = rest + tailSongs()
      ticket = UUID()
      loading = nil
      bus.queued = nil
    }
    rack.log("Stopped \(run.score.summary) · " + reason)
    clearMixPoints()
  }

  private func framesUntilPassage(_ deck: MixDeck) -> Int? {
    guard let run = rack.waiting[deck.song.id], bus.plan == nil else { return nil }
    let gap = run.score.first.cue-deck.position
    if gap < -1/MixDeck.hz {
      rack.cancel(deck.song.id,reason:"cue passed")
      return nil
    }
    if gap > PassageStart.tolerance {
      // During tempo recovery, stop conservatively before the cue.
      return max(1,Int((gap*MixDeck.hz/max(1,deck.speed)).rounded(.down)))
    }
    guard abs(deck.speed-1) < 0.00001 else {
      rack.cancel(deck.song.id,reason:"the previous tempo change is still settling")
      return nil
    }
    let songs = order()
    do { try rack.check(run,order:songs,current:nil,busy:false) }
    catch { rack.cancel(deck.song.id,reason:error.localizedDescription); return nil }
    guard rack.start(deck.song.id) != nil else { return nil }
    run.bind(deck,order:songs)
    clearMixPoints()
    if run.score.leads.count > 1 {
      let rest = Array(songs.dropFirst(run.score.leads.count))
      ticket = UUID()
      loading = nil
      bus.queued = nil
      pending = rest
    }
    for id in run.score.order.dropFirst() { auditions[id] = nil }
    return 0
  }

  private func renderPassage(_ run: PassagePlayer) throws {
    let leader = run.lead
    var head = bus.snapshot
    head.mix = "Passage"
    head.passage = true
    head.bpm = run.score.bpm
    head.incoming = run.remaining.first
    let lo = run.frame, leadIndex = run.leadIndex
    let active = run.active
    head.sourceIDs = active.flatMap { run.sourceIDs[$0] }
    let activeDecks = Set(active.map { run.score.clips[$0].part.deck }).count
    head.layerSummary = "\(activeDecks) " + (activeDecks == 1 ? "deck" : "decks") + " · Beat \(Int(run.progress)+1)"
    head.layerDetail = active.map { i in
      let c = run.score.clips[i]
      return "D\(c.part.deck) · \(c.song.title)" + (c.part.stem.map { " · \($0)" } ?? "") +
        (c.part.loop_beats.map { " · \($0) beats" } ?? "") +
        (c.sample.map { " · sample “\($0.cut.name)”" } ?? "")
    }.joined(separator:"\n")
    guard let pcm = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4096) else {
      throw PlayerIssue("Cannot allocate passage audio.")
    }
    let capture = run.makeCapture(capacity:Int(pcm.frameCapacity),lanes:active)
    do { try run.render(pcm,capture:capture) }
    catch {
      // An unavailable secondary file cannot stop a healthy lead.
      interruptPassage("source read failed",requeue:true)
      prepareNext()
      return
    }
    bus.continueArrival(in:pcm)
    head.decks = run.monitor(from:lo,leader:leadIndex)
    var events = [String]()
    if run.revisionAppliedAt == lo { events.append("Applied revision " + run.score.name) }
    if run.release?.upperBound == run.frame { events.append("Returned to lead · " + run.score.name) }
    if lo == 0 {
      let fx = run.score.draft.parts.compactMap { part -> String? in
        let names = part.effects
        return names.isEmpty ? nil : "D\(part.deck) " + names.joined(separator:" + ")
      }
      events.append((["Started " + run.score.summary] + fx).joined(separator:" · "))
    }
    if run.frame == run.total || active != run.active || leader !== run.lead {
      let peaks = run.readIntervalPeaks()
      let parts = active.map { i in
        let c = run.score.clips[i]
        return "D\(c.part.deck) \(c.song.title)" + (c.part.stem.map { " (\($0))" } ?? "") +
          (c.part.loop_beats == nil ? "" : " loop") + (c.sample.map { " sample “\($0.cut.name)”" } ?? "") +
          String(format:" peak %.3f",peaks[i])
      }
      events.append("\(run.score.name) through beat \(Int(run.progress.rounded())) · " + parts.joined(separator:" / "))
    }
    if run.frame == run.total && run.revision == nil { events.append("Completed " + run.score.summary) }
    // Use the audio clock and existing buffer boundaries. A private rehearsal,
    // a cancelled score or a discarded buffer can never publish a comment.
    let chat = run.score.chatCues.filter {
      let frame = Int((Double($0.beat)*run.score.beat*MixDeck.hz).rounded())
      return lo <= frame && frame < run.frame
    }
    buffers.append(Scheduled(pcm:pcm,head:head,deck:leader,mixedDeck:nil,
                             events:events,chat:chat,score:run.score,
                             references:run.references.filter { lo < $0.end && $0.end <= run.frame },capture:capture,delayMoves:run.delayMoves))
    if bus.current !== run.lead { bus.current = run.lead }
    if run.release?.upperBound == run.frame {
      interruptPassage("returned to lead",requeue:true)
      rack.reconcile(order(),current:bus.current,busy:false)
    } else if run.frame == run.total && run.revision == nil {
      rack.playing = nil
      clearMixPoints()
      rack.reconcile(order(),current:bus.current,busy:false)
    }
    prepareNext()
  }
  private func publish() {
    refreshMixPoints()
    var head = buffers.first?.head ?? (bus.current == nil ? audible : bus.snapshot)
    if let current = bus.current, head.playID == current.playID {
      head.song = current.song
      head.schedule = bus.scheduledPoints
      // A paused buffer still carries the queue as it was when rendered.
      // Until a blend starts, the next title follows the live queue.
      if bus.plan == nil, head.mix.isEmpty {
        head.incoming = bus.queued?.song
        head.plannedMixPoints = bus.scheduledPoints?.status ?? .idle
      }
    }
    if head.mix.isEmpty, let song = head.song, let score = rack.waiting[song.id]?.score {
      head.layerSummary = (score.clips.count == 1 ? "Solo in " : "Layers in ") + radioTime(ceil(max(0,score.first.cue-head.position)))
      head.layerDetail = score.summary
    }
    let upcoming = future()
    // A renderer can have several seconds queued. Use a new plan immediately for
    // the displayed pair, and keep its buffered exit visible until the listener reaches it.
    var status: MixPointStatus
    if !mixPointsEnabled || !head.mix.isEmpty {
      status = .idle
    } else if let hold = heldOpening, head.playID == hold.play {
      status = .reservedOpening
    } else if let source = placementSource, source.playID == head.playID,
              placementDestination?.song.id == (head.incoming ?? upcoming.first)?.id {
      status = placementStatus
    } else if case let .ready(exit, _, _) = head.plannedMixPoints,
              let renderedDeck = buffers.first?.deck, renderedDeck.position >= exit {
      status = head.plannedMixPoints
    } else {
      status = .idle
    }
    if mixPointsEnabled, head.mix.isEmpty, let out = bus.current, let inc = bus.queued,
       out.playID == head.playID, bus.plan == nil, bus.scheduledPoints == nil,
       status == .endBlend || inc.song.handover != .automatic,
       out.song.mixIntent != MixIntent() || inc.song.mixIntent != MixIntent() {
      status = .bounded(exit: bus.fallbackStart(from: out, to: inc),
                        entry: inc.song.mixIntent.enterAfter ?? 0,
                        late: (out.song.mixIntent.exitBefore ?? .infinity) <= out.position)
    }
    let state = OutputState(
      head: head, upcoming: upcoming,
      playing: wantPlay, preparing: loading != nil, immediateTarget: immediateTarget,
      message: problem, failedTrack: failedTrack,
      lastSeek: lastSeek, passageOrigin:liveOrigin(), coverage:rack.coverage(bus.passageStart), routeStatus: routeStatus, playbackRoute: target, mixPoints: status)
    problem = nil
    failedTrack = nil
    DispatchQueue.main.async { self.onChange?(state) }
  }
  @discardableResult private func startPrepared(_ deck: MixDeck) -> Bool {
    // The outgoing track is paused. Only resume the node after the requested
    // file is ready. Discard old render-ahead buffers under their old ticket.
    startOnReady = nil
    immediateTarget = nil
    do {
      try bus.start(deck)
      discardGraph()
      recentMix?.interrupt()
      buffers.removeAll(keepingCapacity: true)
      audible = bus.snapshot
      requestPlayback()
      return true
    } catch {
      failedTrack = deck.song.id
      problem = error.localizedDescription
      return false
    }
  }
  private func prepareNext() {
    guard loading == nil, let first = pending.first, bus.queued == nil || first.id == startOnReady
    else { return }
    prepare(pending.removeFirst())
  }

  func restorePaused(_ song: Song, from play: PlayedTrack) {
    worker.async {
      guard !self.wantPlay, self.bus.current == nil, self.loading == nil, self.pending.isEmpty else { return }
      self.prepare(song, restoring: play)
      self.publish()
    }
  }

  private func prepare(_ song: Song, restoring play: PlayedTrack? = nil) {
    let token = ticket
    loading = song
    preparation.async {
      let result = Result {
        let deck = try MixDeck(song, playID: play?.id ?? UUID())
        if let play {
          deck.reportedPlayback = true
          if let position = play.resumePosition, position > 0, position < deck.duration {
            try deck.seek(position)
          }
        }
        return deck
      }
      self.worker.async {
        guard self.ticket == token else { return }
        let selected = self.loading
        self.loading = nil
        switch result {
        case .success(let deck):
          if let selected { deck.updateSelection(selected) }
          if self.startOnReady == song.id {
            self.startPrepared(deck)
          } else if self.bus.current == nil {
            if self.mixPointsEnabled, play == nil {
              do { try deck.startAtRequestedEntry() }
              catch { self.problem = error.localizedDescription }
            }
            self.bus.current = deck
            self.skip = false
            self.immediateTarget = nil
          } else {
            self.bus.queued = deck
          }
        case .failure(let error):
          if self.immediateTarget == song.id {
            self.immediateTarget = nil
            self.startOnReady = nil
          }
          self.rack.clear("a queued recording could not be opened")
          self.failedTrack = song.id
          self.problem = "Couldn’t open \(song.title). \(error.localizedDescription)"
        }
        self.publish()
        self.prepareNext()
        self.pump()
        self.publish()
      }
    }
  }
  static func openDevice(_ target: RadioOutputRoute, volume: Float) throws -> any RadioPlaybackOutput {
    if target.device.isBuiltIn || target.device.isWireless {
      return try RadioQueueOutput(route: target, volume: volume)
    }
    return try RadioMediaOutput(device: target.device, pinnedUID: target.pinnedUID, volume: volume)
  }

  private func configure() throws -> any RadioPlaybackOutput {
    if let graph { return graph }
    target = resolveRoute()
    guard let target else { throw PlayerIssue("Output unavailable. Connect a speaker or select one in Settings → Playback.") }
    let media = try openOutput(target, volume)
    if let renderer = media as? RadioMediaOutput {
      let token = graphID
      renderer.observeFlush(on: worker) { [weak self] in
        guard let self, self.graphID == token else { return }
        self.rebuild()
      }
    }
    graph = media
    routeStatus = .waitingForPlayback(target.device.name)
    lastPresentation = .now
    return media
  }

  private func cancelRouteRetry() {
    retryRoute?.cancel()
    retryRoute = nil
    retryCount = 0
  }

  private func requestPlayback() {
    let retryingFailure: Bool
    if case .failed = routeStatus { retryingFailure = true } else { retryingFailure = false }
    if !wantPlay || retryingFailure {
      cancelRouteRetry()
      if retryingFailure { failedPreference = nil }
      // A device can disappear between Pause and Play without a HAL notification.
      let next = resolveRoute()
      if next != target || graph?.failure != nil { discardGraph() }
      target = next
      if graph != nil, let next {
        routeStatus = .waitingForPlayback(next.device.name)
      } else {
        routeStatus = .idle
      }
      lastPresentation = .now
    }
    wantPlay = true
  }

  private func cancelPlaybackTimeout() {
    firstPlaybackTimeout?.cancel()
    firstPlaybackTimeout = nil
  }

  private func checkPlaybackStarts() {
    guard firstPlaybackTimeout == nil, case .waitingForPlayback(let name) = routeStatus else { return }
    let token = graphID
    let check = DispatchWorkItem { [weak self] in
      guard let self, graphID == token, wantPlay, case .waitingForPlayback = routeStatus else { return }
      routeFailed(PlayerIssue("Playback on " + name + " did not start. Check the speaker in Mac Sound settings."))
    }
    firstPlaybackTimeout = check
    worker.asyncAfter(deadline: .now() + 8, execute: check)
  }

  private func pauseOutput() {
    monitor?.cancel()
    monitor = nil
    graph?.pause()
  }

  private func discardGraph() {
    cancelPlaybackTimeout()
    graphID = UUID()
    pauseOutput()
    graph = nil
  }

  private func rebuild() {
    retryRoute?.cancel()
    retryRoute = nil
    discardGraph()
    routeStatus = .idle
    pump()
    publish()
  }

  private func routeFailed(_ error: Error) {
    lastRouteFailure = error.localizedDescription
    let delays = [0.35, 1.0, 2.0, 4.0]
    // Mac Sound can publish the AirPlay route before its queue accepts PCM.
    // Give that new session two short retries before excluding it. An
    // established stream that disconnects still gets immediate fallback.
    let alreadyPlaying: Bool
    if case .active = routeStatus { alreadyPlaying = true } else { alreadyPlaying = false }
    let startingAirPlay = target?.device.isAirPlay == true && target?.pinnedUID == ""
      && !alreadyPlaying && retryCount < 2 && ((graph?.timeline.pending ?? 0) == 0 || graph?.failure != nil)
    // A receiver can remain in the HAL inventory after it stops accepting audio.
    if !startingAirPlay, failedPreference == nil, let target,
       target.device.isWireless || (retryCount > 0 && !target.pinnedUID.isEmpty),
       let fallback = RadioOutputRoute.resolve(route, in: devices(), avoiding: target),
       fallback.device.id != target.device.id {
      failedPreference = target
      cancelRouteRetry()
      rebuild()
      return
    }
    discardGraph()
    guard retryCount < delays.count else {
      routeStatus = .failed(error.localizedDescription)
      publish()
      return
    }
    routeStatus = .connecting
    let token = graphID
    let retry = DispatchWorkItem { [weak self] in
      guard let self, graphID == token, wantPlay else { return }
      retryRoute = nil
      pump()
      publish()
    }
    retryRoute = retry
    worker.asyncAfter(deadline: .now() + delays[retryCount], execute: retry)
    retryCount += 1
    publish()
  }

  // HAL can announce a default change before the receiver has channels, or
  // omit the final notification entirely. Recheck away from the producer.
  private func checkDefaultRoute(_ token: UUID) {
    guard !checkingRoute, route.isEmpty || target?.pinnedUID == "",
          ContinuousClock.now - lastRouteCheck >= .seconds(1) else { return }
    lastRouteCheck = .now
    checkingRoute = true
    routeCheck.async { [weak self] in
      guard let self else { return }
      let inventory = self.devices()
      self.worker.async {
        self.checkingRoute = false
        guard self.graphID == token, self.wantPlay,
              inventory.contains(where: \.isSystemDefault) else { return }
        let next = RadioOutputRoute.resolve(self.route, in:inventory, avoiding:self.failedPreference)
        if next != self.target { self.devicesChanged() }
      }
    }
  }

  private func tick(_ token: UUID) {
    guard token == graphID, let graph, wantPlay else { return }
    checkDefaultRoute(token)
    if let error = graph.failure {
      routeFailed(error)
      return
    }
    let presented = graph.presented()
    // The queue checks the actual device on its first callback. If it
    // started on the old speaker, retry before retiring any of this music.
    if let error = graph.failure {
      routeFailed(error)
      return
    }
    if presented > 0 {
      lastPresentation = .now
      if case .waitingForPlayback(let name) = routeStatus {
        cancelPlaybackTimeout()
        routeStatus = .active(name)
        retryCount = 0
      }
      var batch = SetCapture.Batch(generation: setCapture.generation)
      for played in buffers.prefix(presented) {
        setCapture.present(played.head, frames: Int(played.pcm.frameLength), into: &batch)
        // Capture once at presentation. Render-ahead audio can be discarded
        // on seek or resubmitted when the output changes. Gain is downstream.
        if mixPointsEnabled {
          recentMix?.append(played.pcm,head:played.head,score:played.score,references:played.references,pair:played.pair,capture:played.score == nil ? nil : played.capture)
        }
        recorder.append(played.pcm) { [performanceLog] in
          performanceLog.append(played.head,frames:Int(played.pcm.frameLength),passage:played.score?.name,
                                audio:played.pcm,taps:played.capture,score:played.score,moves:played.delayMoves)
        }
        audible = played.head
        reportPlay(played.deck)
        for event in played.events { rack.log(event) }
        for cue in played.chat {
          DispatchQueue.main.async { [weak self] in self?.onMixComment?(cue) }
        }
        if let incoming = played.mixedDeck { reportPlay(incoming) }
      }
      if batch.frames > 0 { DispatchQueue.main.async { [batch] in self.onSetAudio?(batch) } }
      buffers.removeFirst(presented)
    } else if case .active(let name) = routeStatus, !buffers.isEmpty,
              ContinuousClock.now - lastPresentation > .seconds(8) {
      routeFailed(PlayerIssue("Playback stopped on " + name + "."))
      return
    }
    pump()
    // A track can end exactly on a buffer boundary. The next tick then
    // discovers the empty queue without presenting another buffer.
    if presented > 0 || !wantPlay { publish() }
  }
  private func reportPlay(_ deck: MixDeck) {
    guard !deck.reportedPlayback else { return }
    deck.reportedPlayback = true
    let date = Date()
    let play = deck.playID
    let song = deck.song
    DispatchQueue.main.async { self.onPlayed?(play, song, date) }
  }

  private func renderNextBlock(on deck: MixDeck) throws {
    if let hold = heldOpening, deck.position >= hold.deadline { releaseOpening() }
    if let queued = bus.queued, bus.plan == nil, skip || immediateTarget == queued.song.id {
      try bus.begin(prompt: true)
      skip = false
      immediateTarget = nil
    }
    let gap = rack.playing == nil ? framesUntilPassage(deck) : nil
    if let run = rack.playing {
      if let next = run.atRevision() {
        rack.playing = next
        try renderPassage(next)
      } else { try renderPassage(run) }
      return
    }
    var head = bus.snapshot
    guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(min(4096,gap ?? 4096))) else {
      throw PlayerIssue("Unable to allocate audio buffer.")
    }
    let loop = bus.plan?.loop
    let fx = bus.plan?.fx
    var taps: DeckCapture?
    if let next = bus.queued, bus.plan != nil || bus.scheduledPoints != nil || deck.remaining < 40 {
      var ids = [deck.channel:[deck.song.id]]
      // begin() assigns the incoming channel inside render(), possibly
      // partway through this very buffer. Its previous channel can be stale.
      let incomingChannel = bus.plan == nil ? (deck.channel == 1 ? 2 : 1) : next.channel
      ids[incomingChannel,default:[]].append(next.song.id)
      if let layer = loop ?? head.schedule?.overlap.loop {
        ids[deck.channel == 3 ? 2 : 3,default:[]].append(layer.request.id)
      }
      taps = DeckCapture(frames:Int(pcm.frameCapacity),credits:ids,shared:false)
    }
    let incoming = try bus.render(into: pcm, holdForPassage: gap != nil, arrivalBy:incomingCue,capture:taps)
    head.attachRenderedDecks(bus.renderedDecks,loop:loop ?? head.schedule?.overlap.loop)
    head.leadPeak = bus.renderedLeadPeak
    if bus.current !== deck, !rack.waiting.isEmpty {
      rack.reconcile(order(),current:bus.current,busy:false,live:bus.passageStart)
    }
    if pcm.frameLength > 0 {
      var events = [String]()
      if !head.mix.isEmpty && bus.current !== deck {
        var receipt = "Completed \(deck.song.title) → \(head.incoming?.title ?? "next track") · \(head.mix)"
        if let loop { receipt += " · " + loop.title + " · " + loop.request.summary }
        for lane in fx ?? [] { receipt += " · " + lane.summary }
        events.append(receipt)
      }
      var pair: RecentMix.PairStart?
      if let i = bus.scheduledStart, let ref = armedPair,
         ref.pair?.from == deck.song.id, ref.pair?.to == head.incoming?.id {
        pair = .init(reference:ref,frame:i)
      }
      buffers.append(Scheduled(pcm: pcm, head: head, deck: deck, mixedDeck: incoming,
                               events:events,pair:pair,capture:taps))
    }
    prepareNext()
  }
  private func pump() {
    guard wantPlay, retryRoute == nil else { return }
    if case .failed = routeStatus { return }
    if buffers.isEmpty && bus.current == nil {
      cancelPlaybackTimeout()
      pauseOutput()
      routeStatus = .idle
      if loading == nil && pending.isEmpty {
        wantPlay = false
        audible = Playhead()
      }
      return
    }
    let media: any RadioPlaybackOutput
    do { media = try configure() }
    catch { routeFailed(error); return }
    if monitor == nil {
      let token = graphID
      let timer = DispatchSource.makeTimerSource(queue: worker)
      timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40), leeway: .milliseconds(5))
      timer.setEventHandler { [weak self] in self?.tick(token) }
      monitor = timer
      timer.resume()
    }
    do {
      // Retain the unplayed mix across route changes. Replay it in order, up to
      // the new receiver's capacity, before producing another block.
      while media.needsAudio {
        if media.timeline.pending < buffers.count {
          try media.enqueue(buffers[media.timeline.pending].pcm)
          continue
        }
        guard let deck = bus.current else { break }
        do { try renderNextBlock(on: deck) }
        catch {
          wantPlay = false
          pauseOutput()
          problem = error.localizedDescription
          publish()
          return
        }
      }
      if media.timeline.pending > 0 { try media.play() }
      checkPlaybackStarts()
    } catch {
      routeFailed(error)
    }
  }
}
