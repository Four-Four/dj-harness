import RadioBackend
import AppKit
import Combine

struct ChatLine: Identifiable, Codable, Sendable, Equatable {
  var id = UUID()
  var listener: Bool
  var text: String
  var sources: [URL] = []
  var beatportTrack: URL?
  var notebookPDF: URL?
}
private struct Journal: Codable {
  var lines: [ChatLine] = []
  var notes = ""
  var setPlan: String?
  var history: [PlayedTrack] = []
  var samples: [RadioSampleBank.Cut]?
  var phrases: [RadioSampleBank.Phrase]?
}

@MainActor final class Station: ObservableObject {
  let conversations = DirectorConversations()
  let connection = DJConnection()
  let openingClock: OpeningClock
  private static let dismissedRetry = "dismissedDJRequest"
  let setArchive: SetArchive
  let analysisSettings: AnalysisSettings
  @Published var catalog = Catalog([])
  @Published var libraryStatus = "Opening library…"
  @Published private(set) var usingFolder = false
  var databaseLocation: URL? { sources.url(for: "database") ?? LibraryReader.defaultDatabase }
  var musicFolderLocation: URL? { sources.url(for: "musicFolder") }
  var cloudLocation: URL? { sources.url(for: "cloudFolder") }
  @Published var audio = OutputState()
  @Published var lines: [ChatLine] = []
  @Published private(set) var chatRevision = UUID()
  @Published var notes = ""
  @Published private(set) var setPlan = ""
  private var lastRefill: UUID?
  let work: DJWorkLog
  let reviews: SetReviewQueue
  lazy var stemAllowance = StemAllowance(defaults)
  private lazy var stemJobs = makeStemJobs()
  private var stemRevisits = StemRevisits()

  private func makeStemJobs() -> RadioStems? {
    guard StemSeparationService.radioUsesDemucs || StemSet.Model.allCases.contains(where:\.ready) else { return nil }
    return RadioStems(allowance:stemAllowance,render: { try await StemSeparationService.prepareRadio($0) },
      completed: { [weak self] song, files in
        self?.passageScan.refreshStems(song,files:files)
      }, ready: { [weak self] id, set in
        self?.stemRevisits.ready(id,set:set)
      }) { [weak self] text in
      self?.work.playback(text)
    }
  }
  func selectDemucs(_ url: URL?) throws {
    if let url, !StemSeparationService.validInstallation(url) {
      throw PlayerIssue("Choose the folder containing python/bin/python3 and the two HTDemucs model files.")
    }
    if let url { defaults.set(url, forKey: "demucsRuntime") }
    else { defaults.removeObject(forKey: "demucsRuntime") }
    resetStemJobs()
  }

  private func resetStemJobs() {
    let previous = stemJobs
    stemRevisits = StemRevisits()
    stemJobs = makeStemJobs()
    Task { await previous?.cancelAll() }
  }

  let passageScan: PassageScan
  let mixPreferences: MixPreferences
  private var mixFeedback = MixFeedback()
  private var mixChat = MixChat()
  private var djSearches = DJSearchSets()
  private var sampleBank = RadioSampleBank()
  var latestCheck: MixReading? { sampleBank.recent.monitor.recent.last }
  var recentComparisons: [PlaybackCheck] { sampleBank.recent.verification.recent }
  let recording: StationRecording
  private var scheduled: (deadline: ContinuousClock.Instant, task: DJTurn.FollowUp)? {
    didSet {
      work.nextPurpose = scheduled?.task.purpose
      if scheduled == nil { work.nextDate = nil }
    }
  }
  private var caughtUpOn: UUID? {
    didSet { work.caughtUp = caughtUpOn != nil }
  }
  private var previousResearch: String?
  let researchBudget = DJResearchBudget()
  let spending: DJSpending
  private var activeVisit: DJTurn.FollowUp?
  private var listenerInbox: ListenerInbox?
  private var reserve = PlanningReserve()
  private var respondingToListener = false
  private let now: () -> ContinuousClock.Instant
  @Published private(set) var memoryRevision = 0
  @Published private(set) var connectionStatus = "Opening library…"
  @Published private(set) var connectionProgress: ConnectionAnalysis.Progress?
  @Published private(set) var connectionReport: ConnectionAnalysis.Report?
  @Published private(set) var analysisReview: LibraryExploration.Review?
  @Published private(set) var descriptionTotals = DescriptionTotals()
  private var connectionTask: Task<Void, Never>?
  private(set) var analysisModel: String?
  @Published private(set) var showConnectionMenu = false
  private var connectionActivity: AnyCancellable?
  var connectionInBackground: Bool { showConnectionMenu && connectionProgress != nil }
  private var reviewKey: String? {
    catalog.memoryURL.map { "lastDescriptionRun." + $0.lastPathComponent }
  }
  private func checkpoint(_ progress: ConnectionAnalysis.Progress, _ outcome: ConnectionAnalysis.Checkpoint.Outcome) {
    guard let key = reviewKey else { return }
    let receipt = ConnectionAnalysis.Checkpoint(progress, outcome: outcome)
    if let data = try? JSONEncoder().encode(receipt) { defaults.set(data, forKey: key) }
  }
  @Published var working = false
  @Published var indexing = false
  @Published var issue: String?
  @Published var provider: Provider
  @Published private(set) var access: DirectorAccess
  @Published private(set) var chatID: String
  @Published var model: String
  @Published private(set) var web: Bool
  @Published private(set) var beatportDiscovery: Bool
  @Published private(set) var playbackClipSeconds = 0
  @Published private(set) var introduction: PlayedTrack.Introduction?
  private var introductionPlay: UUID?
  @Published var device: String
  @Published private(set) var waitingForAirPlay = false
  private var airPlayWatch: RadioDeviceObservation?
  private var airPlayTimeout: Task<Void, Never>?
  @Published var volume: Double {
    didSet {
      output.setVolume(Float(volume))
      defaults.set(volume, forKey: "volume")
    }
  }
  private let introductionArchive: IntroductionArchive
  let defaults: UserDefaults
  private let output: Output
  private let directorFactory: (() throws -> Director)?
  private let sources: SourceAccess
  private var sessionKeys: [Provider: String] = [:]
  @Published private(set) var history: [PlayedTrack]
  private var lastPlayToLoad: PlayedTrack?
  private var resumeDirectedPlay: UUID?
  private var terminationObserver: AnyCancellable?
  private var wakeObserver: AnyCancellable?
  private var selectionTask: Task<Void, Never>?
  private var indexTask: Task<Void, Never>?
  private var indexVersion = UUID()
  private var version = UUID()
  private var pauseGeneration = 0
  private var automatic = false
  @Published private(set) var localRoute: MusicGraph.Route?
  private var waitingForFirst = false
  private var recentRejected: Set<String> = []
  private var unplayable: Set<String> = []
  private var resumeOnSelection = false
  private var stagedIDs: Set<String> = []
  private var pendingSeek: (token: UUID, id: String, seconds: Double)?

  init(defaults d: UserDefaults = .standard, output: Output = Output(),
       now: @escaping () -> ContinuousClock.Instant = { .now },
       openingClock: OpeningClock? = nil, directorFactory: (() throws -> Director)? = nil) {
    self.openingClock = openingClock ?? OpeningClock()
    self.now = now
    self.directorFactory = directorFactory
    introductionArchive = IntroductionArchive(defaults: d)
    defaults = d
    analysisSettings = AnalysisSettings(defaults: d)
    work = DJWorkLog(d)
    reviews = SetReviewQueue(d)
    setArchive = SetArchive(d)
    spending = DJSpending(d)
    passageScan = PassageScan(d)
    mixPreferences = MixPreferences(d)
    recording = StationRecording(output.recorder,log:output.performanceLog,preferences:d)
    self.output = output
    sources = SourceAccess(defaults: d)
    let p = Provider(rawValue: d.string(forKey: "provider") ?? "") ?? .openAI
    provider = p
    let mode = DirectorAccess(rawValue: d.string(forKey: "access." + p.rawValue) ?? "") ?? .apiKey
    let profile = d.string(forKey: "chatProfile") ?? ""
    access = mode
    chatID = profile
    let selectedModel = d.string(forKey: Self.modelKey(p, mode, profile)) ?? Self.defaultModel(p, mode)
    model = selectedModel
    playbackClipSeconds = Self.playbackAllowance(in: d, provider: p, model: selectedModel, access: mode)
    web = d.object(forKey: "web") as? Bool ?? false
    beatportDiscovery = d.bool(forKey: "beatportDiscovery")
    device = d.string(forKey: "output") ?? ""
    volume = d.object(forKey: "volume") as? Double ?? 0.8
    let j =
      d.data(forKey: "station").flatMap { try? JSONDecoder().decode(Journal.self, from: $0) }
      ?? Journal()
    sampleBank = RadioSampleBank(j.samples ?? [],phrases:j.phrases ?? [])
    output.setRecentMix(sampleBank.recent)
    lines = j.lines
    notes = j.notes
    setPlan = j.setPlan ?? ""
    history = j.history
    lastPlayToLoad = j.history.last
    spending.configure(p, selectedModel, mode)
    terminationObserver = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
      .sink { [weak self] _ in
        self?.setArchive.save()
        if let self, case .interrupted = self.connection.notice {
          self.work.finish(outcome: "Request failed")
          self.cancelSelection()
        }
        self?.work.flushPlayback()
        self?.recording.finishBeforeQuit()
        self?.savePlaybackPosition()
      }
    wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
      .receive(on: DispatchQueue.main)
      .sink { [weak output] _ in output?.systemDidWake() }
    output.onSetAudio = { [weak self] batch in
      guard let self, batch.generation == setArchive.generation else { return }
      setArchive.accept(batch)
      work.presented(batch.frames)
    }
    output.onPerformance = { [weak self] text in self?.work.playback(text) }
    output.onMixComment = { [weak self] cue in self?.postMixComment(cue) }
    output.onChange = { [weak self] in self?.receive($0) }
    output.onPlayed = { [weak self] play, song, date in
      guard let self else { return }
      work.firstOutput(play,track:song.id,at:date)
      let displayed = introductionPlay == play ? introduction : nil
      let note = displayed ?? PlayedTrack.Introduction(preparedFor: song, after: history.last?.trackID)
      var heard = PlayedTrack(song, at: date, id: play, introduction: note)
      heard.directed = automatic
      history.append(heard)
      mixChat.recordsSinceMessage += 1
      if history.count > 100 {
        let count = history.count - 100
        history.prefix(count).forEach(introductionArchive.remember)
        history.removeFirst(count)
      }
      persist()
    }
    output.setVolume(Float(volume))
    output.setMixPoints(true)
    output.setRoute(device)
    refresh()
    // Progress posts may follow the listener's last request in the journal.
    if let message = lines.last(where: { $0.listener }),
       d.string(forKey: Self.dismissedRetry) != message.id.uuidString {
      connection.restore(message, work: work.history.first { $0.kind != .review })
    }
  }
  private static func modelKey(_ p: Provider, _ mode: DirectorAccess, _ profile: String) -> String {
    if mode == .apiKey { return "model." + p.rawValue }
    return p == .openAI ? "model.ChatGPT." + profile : "model.ClaudeConsole"
  }
  private static func defaultModel(_ p: Provider, _ mode: DirectorAccess) -> String {
    mode == .account && p == .openAI ? "" : p.defaultModel
  }
  func savedAccess(_ p: Provider) -> DirectorAccess {
    DirectorAccess(rawValue: defaults.string(forKey: "access." + p.rawValue) ?? "") ?? .apiKey
  }
  func savedModel(_ p: Provider, _ mode: DirectorAccess, _ profile: String) -> String {
    defaults.string(forKey: Self.modelKey(p, mode, profile)) ?? Self.defaultModel(p, mode)
  }
  func didDisconnect(_ p: Provider, profile: String) {
    if provider == p && access == .account && (p == .anthropic || chatID == profile) {
      clearAudioSharing()
      if analysisModel != nil { stopConnections() }
      refreshIntroduction(force: true)
      cancelSelection()
      resetResearch()
      automatic = false
    }
  }
  func hasKey(_ p: Provider) -> Bool { !credential(p).isEmpty }
  func availableModels(_ p: Provider, enteredKey: String) async throws -> [String] {
    let supplied = enteredKey.trimmingCharacters(in: .whitespacesAndNewlines)
    return try await p.availableModels(key: supplied.isEmpty ? credential(p) : supplied)
  }
  private func credential(_ p: Provider) -> String {
    if let key = sessionKeys[p] { return key }
    let key = KeyStore.read(p)
    sessionKeys[p] = key
    return key
  }
  // Live choices apply to station requests. Library exploration has its own permissions.
  func setDiscovery(web enabled: Bool, beatport: Bool) {
    guard enabled != web || beatport != beatportDiscovery else { return }
    let restricted = (web && !enabled) || (beatportDiscovery && !beatport)
    web = enabled
    beatportDiscovery = beatport
    defaults.set(enabled, forKey: "web")
    defaults.set(beatport, forKey: "beatportDiscovery")
    if restricted {
      restartRestrictedSelection()
    }
  }

  @Published private(set) var reviewID: UUID?
  private var reviewingRecording: Bool { reviewID != nil }

  func stopRecordingReview(_ id: UUID) {
    guard reviewID == id else { return }
    cancelSelection(preserveResearch:true)
  }

  func reviewRecording(_ show: PerformanceLog.Show, at position: Double, library: URL, scan: RecordingScan? = nil) {
    guard !working, !audio.playing, catalog.memoryURL == library,
          spending.policy != .local else { return }
    spending.refresh()
    guard spending.mayStart else { issue = DJSpending.Exhausted().localizedDescription; return }
    var director: Director
    do { director = try musicDirector() } catch { issue = error.localizedDescription; return }
    if reviews.active { reviews.interrupt(self) }
    let taskID = UUID()
    version = taskID
    issue = nil
    reviewID = show.id
    working = true
    let prompt = "Review the recording from " + show.date.formatted() + " around " + radioTime(position) + ". Save useful observations."
    lines.append(.init(listener:true,text:prompt))
    director.transcript = work.begin(.review,purpose:prompt,transcript:conversations.playback.begin(model:director.model))
    let snapshot = catalog
    let turn = DJTurn(messages:[],playing:false,spending:spending.metered ? spending : nil,
                      recordingReview:RecordingReview(show,focus:position,catalog:snapshot,scan:scan))
    let allowance = playbackClipSeconds
    selectionTask = Task {
      defer {
        if version == taskID { working = false; reviewID = nil; memoryRevision &+= 1; persist() }
      }
      do {
        let selection = try await director.select(catalog:snapshot,instructions:[prompt],notes:"",history:[],
          current:nil,excluded:[],clipSeconds:allowance,mixPoints:true,dj:turn)
        guard version == taskID, !Task.isCancelled, catalog.memoryURL == library else { return }
        conversations.playback.end("Review finished")
        work.finish(selection,outcome:"Recording reviewed")
        if !selection.reason.isEmpty { lines.append(.init(listener:false,text:selection.reason)) }
        if let warning = selection.memoryIssue { issue = warning }
      } catch {
        guard version == taskID else { return }
        conversations.playback.end("Review stopped")
        work.finish(outcome:"Review stopped")
        issue = error.localizedDescription
      }
    }
  }

  private func restartRestrictedSelection() {
    guard working else { return }
    if reviewingRecording { cancelSelection(preserveResearch:true); return }
    let listener = respondingToListener
    if activeVisit != nil {
      cancelSelection(preserveResearch: true)
      return
    }
    cancelSelection()
    if listener || automatic { plan(replace: listener, listenerTurn: listener) }
  }

  var canSendClips: Bool { AudioComparison.canSendClips(provider, model, access) }

  private static func playbackAllowance(in defaults: UserDefaults, provider: Provider,
                                        model: String, access: DirectorAccess) -> Int {
    let seconds = defaults.integer(forKey: "playbackClipSeconds")
    return AudioComparison.canSendClips(provider, model, access) && [12, 30].contains(seconds) ? seconds : 0
  }

  private func clearAudioSharing() {
    defaults.removeObject(forKey: "playbackClipSeconds")
    playbackClipSeconds = 0
    analysisSettings.audioSeconds = 0
  }

  func setPlaybackClipSeconds(_ seconds: Int) {
    guard canSendClips else { return }
    let previous = playbackClipSeconds
    playbackClipSeconds = [12, 30].contains(seconds) ? seconds : 0
    defaults.set(playbackClipSeconds, forKey: "playbackClipSeconds")
    if playbackClipSeconds < previous { restartRestrictedSelection() }
  }

  func changesAccount(provider p: Provider, access mode: DirectorAccess, profile: String, key: String) -> Bool {
    provider != p || access != mode || (p == .openAI && mode == .account && chatID != profile)
      || (mode == .apiKey && !key.isEmpty)
  }

  func applyModel(provider p: Provider, access mode: DirectorAccess, profile: String,
                  model m: String, key: String, remember: Bool) {
    let requestedModel = m.trimmingCharacters(in: .whitespacesAndNewlines)
    let chosenModel = requestedModel.isEmpty ? Self.defaultModel(p, mode) : requestedModel
    let accountChanged = changesAccount(provider: p, access: mode, profile: profile, key: key)
    guard accountChanged || model != chosenModel else { return }
    cancelSelection()
    resetResearch()
    if accountChanged { clearAudioSharing() }
    // A running analysis keeps its original model. Never carry it across accounts.
    if accountChanged && analysisModel != nil { stopConnections() }
    provider = p
    access = mode
    defaults.set(mode.rawValue, forKey: "access." + p.rawValue)
    if mode == .account && p == .openAI {
      chatID = profile
      defaults.set(profile, forKey: "chatProfile")
    }
    model = chosenModel
    spending.configure(p, chosenModel, mode)
    playbackClipSeconds = Self.playbackAllowance(in: defaults, provider: p, model: chosenModel, access: mode)
    defaults.set(p.rawValue, forKey: "provider")
    defaults.set(model, forKey: Self.modelKey(p, mode, profile))
    if mode == .apiKey && !key.isEmpty {
      let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
      sessionKeys[p] = trimmed
      if remember {
        do { try KeyStore.save(trimmed, for: p) } catch { issue = error.localizedDescription }
      }
    }
    refreshIntroduction(force: true)
    if automatic && audio.playing { plan(replace: false) }
  }
  func readOutputDetails(_ completion: @escaping (String) -> Void) { output.readOutputDetails(completion) }

  func setOutputDevice(_ uid: String, reconnect: Bool = false) {
    cancelAirPlaySelection()
    device = uid
    defaults.set(uid, forKey: "output")
    output.setRoute(uid, reconnect: reconnect)
  }

  // Selecting the generic AirPlay UID cannot choose a receiver. Preserve
  // the current station output until Mac Sound has picked a destination.
  func chooseAirPlay(openSound: () -> Bool) {
    cancelAirPlaySelection()
    if output.macUsesAirPlay() {
      setOutputDevice("", reconnect: true)
      return
    }
    guard openSound() else {
      issue = "Open System Settings → Sound and choose your AirPlay speaker, then select Follow Mac output."
      return
    }
    waitingForAirPlay = true
    airPlayWatch = RadioDeviceObservation(queue: .main) { [weak self] _ in
      Task { @MainActor in self?.checkAirPlaySelection() }
    }
    airPlayTimeout = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(120)) } catch { return }
      self?.cancelAirPlaySelection()
    }
    checkAirPlaySelection()
  }

  func checkAirPlaySelection() {
    if waitingForAirPlay && output.macUsesAirPlay() { setOutputDevice("") }
  }

  func cancelAirPlaySelection() {
    airPlayWatch = nil
    airPlayTimeout?.cancel()
    airPlayTimeout = nil
    if waitingForAirPlay { waitingForAirPlay = false }
  }

  func chooseSource(folder: Bool, cloud: Bool = false) {
    let panel = NSOpenPanel()
    panel.title =
      cloud
      ? "Locate synced rekordbox audio"
      : (folder ? "Open an audio folder" : "Choose the " + LibraryReader.sourceLabel)
    panel.canCreateDirectories = false
    if cloud {
      panel.message = "Select the rekordbox folder inside your synced storage."
      panel.directoryURL =
        cloudLocation
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
          "Library/CloudStorage")
    } else if !folder {
      panel.directoryURL = databaseLocation?.deletingLastPathComponent()
    }
    panel.canChooseFiles = !folder
    panel.canChooseDirectories = folder
    panel.prompt = "Use \(folder ? "Folder" : "Library")"
    if !folder { panel.nameFieldStringValue = LibraryReader.suggestedName }
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try sources.remember(url, for: cloud ? "cloudFolder" : (folder ? "musicFolder" : "database"))
    } catch {
      issue = error.localizedDescription
      return
    }
    defaults.set(folder && !cloud, forKey: "folderMode")
    refresh()
  }
  func useRekordbox() {
    if !usingFolder { resyncLibrary(); return }
    defaults.set(false, forKey: "folderMode")
    refresh()
  }
  // Reading the selected source again must leave the live decks, queue,
  // research permissions and conversation alone.
  func resyncLibrary() {
    guard !indexing, connectionTask == nil else { return }
    indexTask?.cancel()
    readLibrary(resync: true)
  }

  func refresh() {
    reviews.stop(self, reset: true)
    analysisSettings.direction = ""
    localRoute = nil
    indexTask?.cancel()
    indexVersion = UUID()
    dismissConnectionMenu()
    connectionTask?.cancel()
    connectionTask = nil
    analysisModel = nil
    connectionProgress = nil
    conversations.exploration.clear()
    conversations.playback.clear()
    connectionReport = nil
    analysisReview = nil
    descriptionTotals = DescriptionTotals()
    connectionStatus = "Waiting for the library…"
    cancelSelection()
    resetResearch()
    automatic = false
    stagedIDs = []
    unplayable = []
    output.enqueue([], replace: true)
    // Old output callbacks can still be finishing on the producer queue.
    // Give the next library a separate ring and discard in-memory master cuts.
    sampleBank = RadioSampleBank(sampleBank.saved,phrases:sampleBank.persistentPhrases)
    output.setRecentMix(sampleBank.recent)
    recording.library = nil
    usingFolder = defaults.bool(forKey: "folderMode")
    catalog = Catalog([])
    passageScan.set(catalog)
    djSearches = DJSearchSets()
    indexing = false
    readLibrary(resync: false)
  }

  private func readLibrary(resync: Bool) {
    let folder = usingFolder
    let source = folder ? musicFolderLocation : databaseLocation
    let cloud = cloudLocation
    guard let source else {
      libraryStatus = "Choose a music folder or \(LibraryReader.sourceLabel) in Settings → Music source."
      return
    }
    indexing = true
    libraryStatus = "Reading \(folder ? source.lastPathComponent : "rekordbox")…"
    let token = UUID()
    indexVersion = token
    indexTask = Task {
      defer { if token == indexVersion { indexing = false } }
      let job = Task.detached(priority: .userInitiated) {
        if folder { return try await LibraryReader.folder(source) }
        return try LibraryReader.rekordbox(source, cloud: cloud)
      }
      do {
        let c = try await withTaskCancellationHandler(
          operation: { try await job.value }, onCancel: { job.cancel() })
        guard token == indexVersion, !Task.isCancelled else { return }
        var summary = "\(c.songs.count.formatted()) playable · \(folder ? source.lastPathComponent : "rekordbox")"
        if c.unavailable > 0 { summary += " · \(c.unavailable.formatted()) unavailable" }
        if resync {
          guard !c.songs.isEmpty else { throw PlayerIssue("No playable tracks found. Check the music location.") }
          let updated = Task.detached(priority: .utility) {
            var loaded = c
            loaded.sound = try LibrarySoundIndex.load(c.songs, cache: c.analysisCache)
            try Task.checkCancellation()
            loaded.graph = try ConnectionAnalysis.load(loaded)
            return loaded
          }
          let loaded = try await withTaskCancellationHandler(
            operation: { try await updated.value }, onCancel: { updated.cancel() })
          guard token == indexVersion, !Task.isCancelled else { return }
          catalog = loaded
          passageScan.set(loaded)
          djSearches = DJSearchSets()
          unplayable.removeAll()
          updateConnectionStatus(loaded.graph)
          libraryStatus = summary + " · Updated " + Date().formatted(date: .omitted, time: .standard)
          reviews.refresh(self)
          return
        }
        catalog = c
        passageScan.set(c)
        recording.library = c.memoryURL
        var restored = history
        var foundTitles = false
        for i in restored.indices where restored[i].title == nil {
          if let song = c.byID[restored[i].trackID] {
            restored[i].title = song.title
            restored[i].artist = song.artist
            foundTitles = true
          }
        }
        if foundTitles {
          history = restored
          persist()
        }
        libraryStatus = summary
        if c.songs.isEmpty {
          libraryStatus +=
            folder
            ? ". Open a folder containing audio files in Settings."
            : ". Locate your synced audio files in Settings."
        }
        if let play = lastPlayToLoad, let song = play.libraryTrack(in: c) {
          // History can outlive the conversation that selected this track.
          if !lines.isEmpty, play.directed ?? lines.contains(where: \.listener) { resumeDirectedPlay = play.id }
          output.restorePaused(song, from: play)
        }
        guard !c.songs.isEmpty else { connectionStatus = "No playable tracks."; return }
        let measurements = Task.detached(priority: .utility) {
          try LibrarySoundIndex.load(c.songs, cache: c.analysisCache)
        }
        let sound = try await withTaskCancellationHandler(
          operation: { try await measurements.value }, onCancel: { measurements.cancel() })
        guard token == indexVersion, !Task.isCancelled else { return }
        catalog.sound = sound
        await reloadConnections(version: token)
        if token == indexVersion { reviews.refresh(self) }
      } catch {
        if token == indexVersion && !Task.isCancelled {
          libraryStatus = error.localizedDescription + (resync && !catalog.songs.isEmpty ? " Keeping the previous library." : "")
        }
      }
    }
  }
  private func reloadConnections(version token: UUID) async {
    let snapshot = catalog
    let loader = Task.detached(priority: .utility) {
      let graph = try ConnectionAnalysis.load(snapshot)
      let memory = try? snapshot.memoryURL.map(MusicMemory.init)
      return (graph, try? memory?.descriptionTotals(), try? memory.flatMap(LibraryExploration.Review.display))
    }
    do {
      let (graph, totals, review) = try await withTaskCancellationHandler(operation: { try await loader.value },
                                                                 onCancel: { loader.cancel() })
      guard token == indexVersion, !Task.isCancelled else { return }
      catalog.graph = graph
      descriptionTotals = totals ?? DescriptionTotals()
      analysisReview = review
      if connectionReport == nil, let key = reviewKey, let data = defaults.data(forKey: key),
         let previous = try? JSONDecoder().decode(ConnectionAnalysis.Checkpoint.self, from: data) {
        connectionReport = .init(previous: previous)
      }
      updateConnectionStatus(graph)
      if totals == nil && snapshot.memoryURL != nil { connectionStatus += " · Usage history unavailable" }
    } catch {
      guard token == indexVersion, !Task.isCancelled else { return }
      connectionStatus = error.localizedDescription
      // Metadata links still work if the optional library database is unavailable.
      let fallback = await Task.detached(priority: .utility) {
        try? MusicGraph(catalog: snapshot, profiles: [:])
      }.value
      if token == indexVersion, let fallback { catalog.graph = fallback }
    }
  }

  private func updateConnectionStatus(_ graph: MusicGraph) {
    connectionStatus = "\(graph.count.formatted()) indexed · \(graph.sampled.formatted()) sampled · \(graph.interpreted.formatted()) reviewed by model"
    if graph.pairingCount > 0 { connectionStatus += "\n\(graph.pairingCount.formatted()) saved \(graph.pairingCount == 1 ? "pairing" : "pairings")" }
    if !graph.material.isEmpty {
      connectionStatus += "\n\(graph.material.count.formatted()) request only · \(graph.pendingDescriptions.formatted()) left to describe"
    }
  }

  func buildConnections(usingModel: Bool, limit: Int, effort: DescriptionEffort = .automatic,
                        comparisonIDs: [String]? = nil, exploration: LibraryExploration.Options? = nil) {
    guard !indexing, connectionTask == nil, catalog.graph.count > 0 else { return }
    dismissConnectionMenu()
    let director: Director?
    do {
      var reviewer = usingModel ? try musicDirector() : nil
      reviewer?.descriptionEffort = effort
      if exploration != nil {
        reviewer?.transcript = conversations.exploration.begin(model: model, reset: true)
      }
      director = reviewer
    } catch {
      connectionReport = .init(usingModel: usingModel, progress: .init(), failure: error.localizedDescription)
      return
    }
    if exploration != nil { analysisSettings.direction = "" }
    let library = catalog
    let token = indexVersion
    connectionReport = nil
    let initial = ConnectionAnalysis.Progress(exploration: exploration == nil ? nil : .init())
    analysisModel = director?.model
    connectionProgress = initial
    if usingModel { checkpoint(initial, .interrupted) }
    connectionTask = Task {
      let job = Task.detached(priority: .utility) {
        let report: @Sendable (ConnectionAnalysis.Progress) async -> Void = { update in
          await MainActor.run {
            if token == self.indexVersion {
              if let analysis = update.exploration,
                 update.saved != self.connectionProgress?.saved ||
                 analysis.handoffs != self.connectionProgress?.exploration?.handoffs {
                self.memoryRevision &+= 1
              }
              self.connectionProgress = update
              if usingModel { self.checkpoint(update, .interrupted) }
            }
          }
        }
        if let exploration, let director {
          return try await LibraryExploration.run(library, director: director, options: exploration, report: report)
        }
        return try await ConnectionAnalysis.run(library, director: director, limit: limit,
                                                 comparisonIDs: comparisonIDs, report: report)
      }
      let result = await withTaskCancellationHandler(operation: { await job.result },
                                                      onCancel: { job.cancel() })
      guard token == indexVersion else { return }
      connectionActivity = nil
      switch result {
      case .success(let progress):
        if usingModel { checkpoint(progress, .complete) }
        connectionReport = .init(usingModel: usingModel, progress: progress)
      case .failure(let error):
        if usingModel {
          checkpoint(connectionProgress ?? .init(), Task.isCancelled ? .stopped : ConnectionAnalysis.Checkpoint.reason(error))
        }
        connectionReport = .init(usingModel: usingModel, progress: connectionProgress ?? .init(),
                                 stopped: Task.isCancelled, failure: error.localizedDescription)
      }
      if exploration != nil {
        conversations.exploration.end(connectionReport?.message.components(separatedBy: " · ").first ?? "Finished")
      }
      // A cancelled task cannot load the checkpoint itself.
      let reload = Task { await reloadConnections(version: token) }
      await reload.value
      if token == indexVersion {
        analysisModel = nil
        connectionProgress = nil
        connectionTask = nil
      }
    }
  }

  func runConnectionsInBackground() {
    guard let connectionTask, !connectionTask.isCancelled, connectionProgress != nil,
          connectionReport == nil, connectionActivity == nil else { return }
    // A finite, explicitly requested activity. Let the display sleep normally.
    let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated,
      reason: "\(RadioIdentity.title) is building musical connections")
    connectionActivity = AnyCancellable { ProcessInfo.processInfo.endActivity(activity) }
    showConnectionMenu = true
  }

  func dismissConnectionMenu() {
    connectionActivity = nil
    showConnectionMenu = false
  }

  func stopConnections() {
    connectionActivity = nil
    connectionTask?.cancel()
  }

  private func resetResearch() {
    if reviews.active { reviews.stop(self) }
    scheduled = nil
    caughtUpOn = nil
    previousResearch = nil
    reserve = PlanningReserve()
    work.failed = false
    researchBudget.reset()
  }

  func setDJPolicy(_ policy: DJSpending.Policy) {
    guard policy != spending.policy else { return }
    let stopped = researchBudget.disabled
    cancelSelection()
    resetResearch()
    if stopped { researchBudget.stop() }
    spending.set(policy)
    lastRefill = nil
    if policy != .local, localRoute != nil {
      localRoute = nil
      automatic = true
    }
  }

  private func scheduleResearch(_ task: DJTurn.FollowUp, delay: Int? = nil) {
    guard !researchBudget.disabled, !work.failed else { return }
    let seconds = delay ?? task.seconds
    scheduled = (now().advanced(by: .seconds(seconds)), task)
    work.nextDate = Date().addingTimeInterval(TimeInterval(seconds))
    if !spending.metered { researchBudget.propose(task) }
  }

  // Offer once the decks are ready, even if choose_tracks omitted check_back.
  // This runs on state changes from the player. No timer or extra model call
  // is needed to request permission, and no request goes out on an empty balance.
  private func continueResearch(_ state: OutputState) {
    guard automatic, !working, !researchBudget.disabled, !work.failed,
          state.playing, let play = state.head.playID, !state.upcoming.isEmpty,
          (state.head.mix.isEmpty || state.head.passage), state.immediateTarget == nil,
          !waitingForFirst, stagedIDs.isEmpty else { return }
    // Queue refills have already had priority. Preserve any requested
    // check-back and never start a visit on an unapproved balance.
    let authorized = spending.metered ? spending.mayStart : researchBudget.remaining > 0
    if authorized, !state.coverage.stemWatches.isEmpty, !catalog.songs.isEmpty,
       scheduled.map({ $0.deadline > now() }) ?? true,
       stemRevisits.claimVisit(state.coverage.stemWatches) {
      plan(replace:false,visit:.stems)
      return
    }
    guard caughtUpOn != play else { return }
    let newTrack = caughtUpOn != nil
    if newTrack { caughtUpOn = nil }
    if scheduled == nil, reserve.due(state.coverage,lead:play) {
      scheduleResearch(.arrange)
    }
    if scheduled == nil && (!spending.metered || newTrack) { scheduleResearch(.ongoing) }
    guard let scheduled, scheduled.deadline <= now(), authorized else { return }
    self.scheduled = nil
    plan(replace: false, visit: scheduled.task)
  }

  func resumeResearch() {
    work.failed = false
    caughtUpOn = nil
    researchBudget.allowQuestions()
    if spending.metered { scheduleResearch(.ongoing) }
    // Wait for the next output update so a due queue refill gets priority.
  }

  func stopResearch() {
    reviews.stop(self)
    if activeVisit != nil {
      let refill = lastRefill
      cancelSelection()
      lastRefill = refill
    }
    scheduled = nil
    work.failed = false
    caughtUpOn = nil
    researchBudget.stop()
    reserve = PlanningReserve()
  }

  func answerResearch(_ id: UUID, count: Int?) {
    guard researchBudget.question?.id == id else { return }
    if let count {
      researchBudget.approve(count, for: id)
      reviews.permissionGranted(self)
    } else {
      stopResearch()
    }
  }

  func send(_ text: String) {
    let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty else { return }
    if openingClock.question != nil, researchBudget.question == nil {
      switch prompt.lowercased() {
      case "yes", "yes please", "allow 3 more minutes": openingClock.answer(true); return
      case "no", "no thanks": openingClock.answer(false); return
      default: break
      }
    }
    // Resolve permissions locally. Never send an approval to the model or
    // interpret it later as a new musical direction.
    if let id = researchBudget.question?.id {
      switch researchBudget.interpret(prompt, mixQuestionOpen: mixFeedback.waitingForAnswer) {
      case .allow(let amount): answerResearch(id, count: amount); return
      case .decline: answerResearch(id, count: nil); return
      case .quote: return
      case .other: break
      }
    }
    if ["stop research", "stop background research"].contains(prompt.lowercased()) {
      stopResearch()
      return
    }
    let command = prompt.split(maxSplits: 1, whereSeparator: \.isWhitespace)
    let direct = command.first?.lowercased() == "/notes"
    let wantsPages = prompt.localizedCaseInsensitiveContains("handwritten") &&
      prompt.localizedCaseInsensitiveContains("set notes")
    if direct || (wantsPages && (setArchive.sets.isEmpty || !spending.mayStart)) {
      lines.append(.init(listener: true, text: prompt))
      if let set = setArchive.sets.first {
        exportNotes(SetNotes(set, title: direct && command.count > 1 ? String(command[1]) : ""))
      } else {
        lines.append(.init(listener:false,text:"Play a track first. Set notes start with the first audio played on this Mac."))
      }
      persist()
      return
    }
    submitMusicRequest(prompt, mac: true)
  }

  private func postMixComment(_ cue: MixChat.Cue) {
    guard cue.direction == mixChat.direction, automatic, pendingSeek == nil,
          !(working && (listenerInbox == nil || listenerInbox?.hasPending == true)) else { return }
    if publishChat(cue.text) { listenerInbox?.posted(cue.text) }
  }

  private func publishChat(_ text: String) -> Bool {
    guard !lines.suffix(5).contains(where:{ !$0.listener && $0.text == text }) else { return false }
    lines.append(.init(listener:false,text:text))
    mixChat.recordsSinceMessage = 0
    persist()
    return true
  }

  private func submitMusicRequest(_ prompt: String, voiceID: String? = nil, mac: Bool = false) {
    if voiceID == nil, audio.playing, pendingSeek == nil, ListenerEvidence.isFeedback(prompt),
       let db = catalog.memoryURL {
      let recent = sampleBank.recent, end = recent.seconds, plan = setPlan
      ListenerEvidence.queue.async { [weak self] in
        let id = try? ListenerEvidence.save(prompt,at:end,in:recent,db:db,plan:plan)
        Task { @MainActor [weak self] in
          guard let self, self.catalog.memoryURL == db else { return }
          if id != nil { self.memoryRevision &+= 1; self.work.playback("Feedback saved with the preceding audio") }
          else { self.work.playback("No eligible audio to attach to that comment") }
        }
      }
    }
    // Ordinary feedback rides the existing turn, including while an opening
    // is being prepared. Transport and explicit redirects take priority.
    if working, connection.notice == nil, let inbox = listenerInbox, voiceID == nil,
       !ListenerInbox.interrupts(prompt), researchBudget.question == nil {
      let message = String(prompt.prefix(16000))
      lines.append(.init(listener:true,text:message))
      mixFeedback.listenerSpoke()
      mixPreferences.dismiss()
      openingClock.clearChoice()
      inbox.add(message)
      persist()
      return
    }
    let prompt = prompt.lowercased().hasPrefix("/now ") ? String(prompt.dropFirst(5)) : prompt
    // A listener can ask for silence or a change of direction mid-passage.
    mixChat = MixChat()
    mixFeedback.listenerSpoke()
    mixPreferences.dismiss()
    let refill = lastRefill
    cancelSelection()
    lastRefill = refill
    issue = nil
    caughtUpOn = nil
    lines.append(.init(listener: true, text: String(prompt.prefix(16000))))
    persist()
    if spending.policy == .local {
      let query = prompt.replacingOccurrences(of: #"(?i)^play\s+"#, with: "", options: .regularExpression)
      let blocked = unplayable.union(catalog.material.keys)
      let seed = prompt.lowercased() == "play"
        ? (audio.head.song ?? catalog.songs.first { !blocked.contains($0.id) })
        : catalog.search(["query":query, "limit":1], excluding:blocked).first
      if let seed { playConnections(from: seed, route: .explore) }
      else { issue = "Local playback can match a title, artist or genre. Choose an hourly budget to chat with the DJ." }
      return
    }
    // Do not change transport, the prepared queue or refill state for a question.
    plan(replace: true, listenerTurn: true, mac: mac)
  }
  func reconnectDJ() {
    switch connection.notice {
    case .interrupted:
      connection.resume()
    case .saved(let id):
      guard !working, !audio.playing, !catalog.songs.isEmpty,
            lines.last(where: { $0.listener })?.id == id else { return }
      issue = nil
      // A new process has no live provider session. Keep the journal intact
      // and start a fresh turn only on an explicit request from the listener.
      plan(replace: true, listenerTurn: true)
    case nil: break
    }
  }

  func dismissRetry() {
    guard case .saved(let id) = connection.notice else { return }
    defaults.set(id.uuidString, forKey: Self.dismissedRetry)
    connection.cancel()
  }

  func stopDJ() {
    reviews.stop(self)
    if activeVisit != nil { stopResearch(); return }
    cancelSelection()
    resetResearch()
    automatic = false
    resumeDirectedPlay = nil
  }

  func toggle() {
    if audio.playing {
      if activeVisit != nil { cancelSelection(preserveResearch: true) }
      pauseGeneration &+= 1
      resumeOnSelection = false
      output.setPlaying(false)
    } else if audio.head.song != nil || !audio.upcoming.isEmpty {
      if let resumeDirectedPlay, resumeDirectedPlay == (audio.head.playID ?? lastPlayToLoad?.id) {
        automatic = true
        self.resumeDirectedPlay = nil
      }
      resumeOnSelection = true
      output.setPlaying(true)
    } else if !catalog.songs.isEmpty && lines.contains(where: \.listener) {
      automatic = true
      resumeOnSelection = true
      plan(replace: true)
    }
  }
  func skip() {

    if let id = audio.head.song?.id { recentRejected.insert(id) }
    output.next()
    if automatic && audio.upcoming.isEmpty && !working { plan(replace: false) }
  }
  func seek(_ seconds: Double, trackID: String) {
    guard audio.head.song?.id == trackID, seconds.isFinite else { return }

    let target = min(max(0, seconds), audio.head.duration)
    let token = UUID()
    pendingSeek = (token, trackID, target)
    audio.head.position = target
    output.seek(to: target, trackID: trackID, token: token)
  }
  func audition(_ song: Song) {
    if localRoute != nil { stopLocalRadio() }
    lastPlayToLoad = nil
    resumeDirectedPlay = nil
    automatic = false
    cancelSelection()
    stagedIDs = []
    if audio.head.song?.id == song.id {
      output.setPlaying(true)
      return
    }

    output.enqueue([song], replace: true, start: true, mixNowFrom: audio.head.song?.id)
  }

  func playConnections(from song: Song, route: MusicGraph.Route) {
    cancelSelection()
    lastPlayToLoad = nil
    resumeDirectedPlay = nil
    automatic = false
    localRoute = route
    issue = nil
    stagedIDs = []


    extendConnections(from: song, route: route, starting: true)
  }

  func stopLocalRadio() {
    localRoute = nil
    cancelSelection()
    stagedIDs = []
    output.enqueue([], replace: true)
  }

  private func localRefill() {
    guard !working, audio.playing, audio.upcoming.count <= 1,
          let seed = audio.upcoming.last ?? audio.head.song else { return }
    lastRefill = audio.head.playID
    extendConnections(from: seed, route: .explore, starting: false)
  }

  private func extendConnections(from seed: Song, route: MusicGraph.Route, starting: Bool) {
    let library = catalog
    let past = history.map(\.trackID)
    var blocked = unplayable.union(recentRejected)
    if let playing = audio.head.song { blocked.insert(playing.id) }
    if !starting { blocked.formUnion(audio.upcoming.map(\.id)) }
    let token = UUID()
    version = token
    working = true
    let pause = pauseGeneration
    selectionTask = Task {
      let choices = await Task.detached(priority: .userInitiated) {
        library.localContinuation(from: seed, route: route, history: past, excluded: blocked)
      }.value
      guard token == version, !Task.isCancelled else { return }
      working = false
      let change = starting && audio.head.song?.id != seed.id
      let songs = change ? [seed] + choices : choices
      if choices.isEmpty {
        localRoute = nil
        if !starting && audio.upcoming.isEmpty { automatic = false }
        issue = "No further connections on this route. Try Explore or choose another track."
      }
      stagedIDs = Set(songs.map(\.id))
      output.enqueue(songs, replace: starting, start: starting && pauseGeneration == pause,
                     mixNowFrom: change ? audio.head.song?.id : nil)
    }
  }

  func exportNotes(_ draft: SetNotes) {
    let revision = chatRevision
    Task {
      do {
        let url = try await Task.detached(priority: .utility) {
          try SetNotebookPDF.export(draft)
        }.value
        guard revision == chatRevision else { return }
        let count = draft.set.leadCount
        let layers = draft.set.cues.count - count
        let summary = "\(count) \(count == 1 ? "lead" : "leads") · \(layers) \(layers == 1 ? "layer" : "layers")"
        lines.append(.init(listener: false, text: "\(draft.title) · \(PlayedSet.clock(draft.set.duration)) · \(summary)", notebookPDF: url))
        persist()
      } catch {
        if revision == chatRevision { issue = "Could not save the set notes. " + error.localizedDescription }
      }
    }
  }

  private func finishNotebook(clear: Bool = false) {
    setArchive.finish(clear: clear)
    output.newSet(setArchive.generation)
  }

  func newChat() {
    finishNotebook()
    let researchStopped = researchBudget.disabled
    clearChatAndQueue()
    work.newChat()
    if researchStopped { researchBudget.stop() }
    reviews.finishRecent(self)
    persist()
  }

  func resetSession() {
    reviews.stop(self)
    finishNotebook(clear: true)
    recording.stop()
    clearChatAndQueue()
    conversations.playback.clear()
    work.clear()
    history = []
    lastPlayToLoad = nil
    introductionArchive.clear()
    persist()
  }

  private func clearChatAndQueue() {
    resetStemJobs()
    localRoute = nil
    // Invalidate the old turn before clearing its queue. A late selection must
    // not overwrite the new conversation or restart automatic refills.
    cancelSelection()
    resetResearch()
    automatic = false
    resumeOnSelection = false
    mixPreferences.dismiss()
    mixFeedback = MixFeedback()
    mixChat = MixChat()
    lines = []
    notes = ""
    setPlan = ""
    djSearches = DJSearchSets()
    sampleBank = RadioSampleBank()
    output.setRecentMix(sampleBank.recent)
    resumeDirectedPlay = nil
    recentRejected = []
    stagedIDs = []
    issue = nil
    output.enqueue([], replace: true, clearDirections: true)
    chatRevision = UUID()
  }
  private func persist() {
    if lines.count > 100 { lines.removeFirst(lines.count - 100) }
    if let data = try? JSONEncoder().encode(Journal(lines: lines, notes: notes, setPlan: setPlan, history: history, samples: sampleBank.saved, phrases: sampleBank.persistentPhrases)) {
      defaults.set(data, forKey: "station")
    }
  }
  func savePlaybackPosition() {
    guard let last = history.indices.last else { return }
    let head = audio.head
    let position: Double
    if head.playID == history[last].id {
      position = head.position
    } else if head.incoming?.id == history[last].trackID, let incoming = head.incomingPosition {
      position = incoming
    } else { return }
    guard position.isFinite, history[last].resumePosition != position else { return }
    history[last].resumePosition = position
    persist()
  }
  private func cancelSelection(preserveResearch: Bool = false) {
    openingClock.finish()
    reviewID = nil
    if reviews.active { reviews.interrupt(self) }
    if preserveResearch, let visit = activeVisit, visit != .stems { scheduled = (now(), visit) }
    if !preserveResearch { scheduled = nil }
    activeVisit = nil
    researchBudget.withdraw()
    if let scheduled, !spending.metered { researchBudget.propose(scheduled.task) }
    respondingToListener = false
    listenerInbox = nil
    version = UUID()
    conversations.playback.end("Stopped")
    work.finish(outcome: preserveResearch ? "Interrupted" : "Stopped")
    if !preserveResearch { lastRefill = nil }
    selectionTask?.cancel()
    connection.cancel()
    selectionTask = nil
    working = false
    waitingForFirst = false
  }
  private func receive(_ state: OutputState) {
    spending.refresh()
    let prior = audio
    if state.playing, case .saved = connection.notice { dismissRetry() }
    var display = state
    if let seek = pendingSeek {
      if state.lastSeek == seek.token || state.head.song?.id != seek.id {
        pendingSeek = nil
      } else {
        display.head.position = seek.seconds
      }
    }
    if display.routeStatus != audio.routeStatus {
      if case .failed(let message) = display.routeStatus { issue = message }
      else if case .failed(let previous) = audio.routeStatus, issue == previous { issue = nil }
    }
    audio = display
    if display.playing && reviewingRecording { cancelSelection(preserveResearch:true) }
    if display.playing != prior.playing || prior.head.playID != display.head.playID
        || prior.upcoming.map(\.id) != display.upcoming.map(\.id), let jobs = stemJobs {
      let live = [display.head.song,display.upcoming.first].compactMap { $0 }
      let protected = ([display.head.song].compactMap { $0 } + display.upcoming).map(\.url)
      let upgrade = display.playing && (!prior.playing || prior.head.playID != display.head.playID
        || prior.upcoming.first?.id != display.upcoming.first?.id)
      Task {
        await jobs.protectPlayback(protected)
        if upgrade { await jobs.upgradeCached(live) }
      }
    }
    if prior.playing && !display.playing {
      work.flushPlayback()
      if display.head.song == nil && display.upcoming.isEmpty { finishNotebook() }
      else { setArchive.save() }
      reviews.finishRecent(self)
    }
    if display.head.song != nil || (state.failedTrack != nil && lastPlayToLoad?.trackID == state.failedTrack) {
      lastPlayToLoad = nil
    }
    if !display.playing, display.head.song == nil, let ended = prior.head.playID,
       let last = history.indices.last, history[last].id == ended, history[last].resumePosition != nil {
      history[last].resumePosition = nil
      persist()
    } else if (prior.playing && !display.playing) || state.lastSeek != prior.lastSeek {
      savePlaybackPosition()
    }
    if prior.head.playID != display.head.playID {
      mixFeedback.observe(from: prior.head, to: display.head)
      if !prior.head.mix.isEmpty, let source = prior.head.song?.id, let target = display.head.song?.id,
         prior.head.incoming?.id == target, let url = catalog.memoryURL {
        let style = prior.head.mix, finish = prior.head.position
        let directed = automatic
        let recent = sampleBank.recent
        let end = recent.seconds
        Task { [weak self] in
          do {
            try await Task.detached(priority: .utility) {
              let checks = recent.monitor.evidence(from:source,to:target,end:end)
              try MusicMemory(url).recordMix(from: source, to: target, style: style, finish: finish, checks:checks)
            }.value
            guard let self, catalog.memoryURL == url else { return }
            reviews.played(self, directed: directed)
            if !audio.playing { reviews.finishRecent(self) }
          } catch { self?.work.playback("Could not save transition. " + error.localizedDescription) }
        }
      }
    }
    refreshIntroduction()
    if let error = state.message {
      issue = error
      if let id = state.failedTrack {
        unplayable.insert(id)
        stagedIDs.remove(id)
      } else {
        automatic = false
        localRoute = nil
        stagedIDs = []
      }
    }
    if waitingForFirst && (state.head.song != nil || !state.upcoming.isEmpty) {
      waitingForFirst = false
    }
    stagedIDs.subtract(state.upcoming.map(\.id))
    if let id = state.head.song?.id { stagedIDs.remove(id) }
    if let localRoute, state.playing, let seed = state.head.song, state.head.mix.isEmpty,
       state.immediateTarget == nil, state.upcoming.isEmpty, !working, stagedIDs.isEmpty {
      extendConnections(from: seed, route: localRoute, starting: false)
    }
    // Never run two DJs. A queue running dry takes priority over an optional visit.
    let refillDue = automatic && state.playing && state.head.song != nil && (state.head.mix.isEmpty || state.head.passage)
      && state.immediateTarget == nil && state.upcoming.count <= 1
      && (state.upcoming.isEmpty || lastRefill == nil || lastRefill != state.head.playID)
      && !waitingForFirst && stagedIDs.isEmpty
    if activeVisit != nil, !state.playing || (refillDue && state.upcoming.isEmpty && listenerInbox?.received != true) {
      cancelSelection(preserveResearch: true)
    }
    if refillDue && !working {
      plan(replace: false)
    } else {
      continueResearch(state)
    }
  }
  func reviewSaved(_ url: URL, graphChanged: Bool) async {
    memoryRevision &+= 1
    guard graphChanged else { return }
    do {
      let notes = try await Task.detached(priority: .utility) { try MusicMemory(url).connectionNotes() }.value
      if catalog.memoryURL == url { catalog.graph.apply(notes) }
    } catch { work.playback("Could not refresh pairings. " + error.localizedDescription) }
  }

  func musicDirector() throws -> Director {
    if let directorFactory { return try directorFactory() }
    var director = Director(
      provider: provider, model: model, key: access == .apiKey ? credential(provider) : "",
      web: web, beatportDiscovery: beatportDiscovery, access: access)
    let effort = DescriptionEffort(rawValue:defaults.string(forKey:"descriptionReasoningEffort") ?? "") ?? .automatic
    if DescriptionEffort.choices(provider:provider,model:model).contains(effort) {
      director.descriptionEffort = effort
    }
    if access == .account {
      if provider == .openAI {
        let id = chatID
        director.accountToken = { try await ChatLogin().accessToken(id) }
      } else {
        director.accountToken = { try await ConsoleLogin.token() }
      }
    } else if director.key.isEmpty {
      throw PlayerIssue("Open Settings → AI model to sign in or enter a \(provider.rawValue) API key.")
    }
    return director
  }
  // Older journals can contain an introduction. Restoring one is a local
  // history lookup, with no model request and no per-buffer speech work.
  func refreshIntroduction(force: Bool = false) {
    let play = audio.head.playID
    guard force || introductionPlay != play else { return }
    introductionPlay = play
    introduction = nil
    guard localRoute == nil, let song = audio.head.song, let play else { return }
    let previous = history.prefix { $0.id != play }.last?.trackID
    if let note = PlayedTrack.Introduction(preparedFor: song, after: previous)
        ?? history.last(where: { $0.id == play })?.introduction {
      showIntroduction(note, for: play)
    }
  }

  private func showIntroduction(_ note: PlayedTrack.Introduction, for play: UUID) {
    introduction = note
    // Incoming audio can enter History during the blend, before it becomes Now Playing.
    guard let index = history.lastIndex(where: { $0.id == play }),
      history[index].introduction != note else { return }
    history[index].introduction = note
    persist()
  }
  @MainActor private final class OpeningState {
    var head: Playhead?
    var reservedPlay: UUID?
    var access = PassageAccess(nil)
  }

  private func plan(replace: Bool, listenerTurn: Bool = false, visit: DJTurn.FollowUp? = nil,
                    voiceID: String? = nil, mac: Bool = false) {
    guard !working, listenerTurn || !catalog.songs.isEmpty else { return }
    if reviews.active { reviews.interrupt(self) }
    spending.refresh()
    if !spending.mayStart {
      if listenerTurn { issue = DJSpending.Exhausted().localizedDescription }
      else if visit == nil { localRefill() }
      return
    }
    var director: Director
    do { director = try musicDirector() } catch {
      issue = error.localizedDescription
      if visit != nil { work.failed = true } else { automatic = false }
      return
    }
    if director.provider != provider || director.model != model || director.access != access {
      spending.configure(director.provider, director.model, director.access)
    }
    let token = UUID()
    version = token
    working = true
    let restarting = listenerTurn && connection.notice != nil
    connection.cancel()
    let purpose = visit?.purpose ?? (listenerTurn ? lines.last?.text : audio.head.song?.title) ?? ""
    director.transcript = work.begin(visit != nil ? .research : listenerTurn ? .listener : .refill,
      purpose: purpose, transcript: conversations.playback.begin(model: director.model))
    activeVisit = visit
    respondingToListener = listenerTurn
    if listenerTurn && !audio.playing {
      work.startOpening(.init(director), memory: catalog.memoryURL, starts: setArchive.sets.map(\.date))
    }
    let limit = spending.metered ? 0 : analysisSettings.options(canSendClips: false).replies
    let seekToken = audio.lastSeek, play = audio.head.playID, anchors = audio.passageOrigin
    let opening = OpeningState()
    opening.access = PassageAccess(anchors)
    let inbox = voiceID == nil ? ListenerInbox { [weak self] text in
      guard let self, self.working, self.version == token, !Task.isCancelled else { return false }
      return self.publishChat(text)
    } : nil
    listenerInbox = inbox
    let pauseAtRequest = pauseGeneration
    var startOpening: (@MainActor @Sendable ([Song],[PassagePlayer]) async throws -> Playhead)?
    if listenerTurn && !audio.playing && !audio.preparing && pendingSeek == nil && voiceID == nil {
      startOpening = { [weak self] songs,runs in
        guard let self, let song = songs.first else { throw CancellationError() }
        @MainActor func unchanged() -> Bool {
          !Task.isCancelled && self.version == token && self.pauseGeneration == pauseAtRequest &&
            !self.audio.playing && !self.audio.preparing && self.audio.head.playID == play && inbox?.hasPending != true &&
            self.pendingSeek == nil && self.audio.lastSeek == seekToken && opening.head == nil
        }
        guard unchanged() else { throw CancellationError() }
        let deck: MixDeck
        do { deck = try await Task.detached(priority:.userInitiated) { try MixDeck(song) }.value }
        catch { throw PlayerIssue("Cannot open this recording. Choose another.") }
        guard unchanged() else { throw CancellationError() }
        if !runs.isEmpty {
          let rack = PassageRack()
          try rack.armBatch(runs,order:songs,current:deck,busy:false,live:nil)
        }
        self.openingClock.finish()
        self.work.expectOpening(song.id,play:deck.playID)
        let reservePair = songs.count == 2 && runs.isEmpty
        if reservePair { opening.reservedPlay = deck.playID }
        await withCheckedContinuation { done in
          self.output.enqueue(songs,replace:true,start:true,prepared:deck,protectMix:true,
                              origin:play,passages:runs,passageOrigin:anchors,openFromPause:play != nil,
                              reserveOpening:reservePair,openingDone:{ done.resume() })
        }
        guard self.version == token, !Task.isCancelled, self.audio.head.playID == deck.playID,
              self.audio.playing, self.pauseGeneration == pauseAtRequest else { throw CancellationError() }
        opening.head = self.audio.head
        opening.access = PassageAccess(self.audio.passageOrigin)
        self.automatic = true
        self.reserve = PlanningReserve()
        self.localRoute = nil
        self.resumeDirectedPlay = nil
        self.resumeOnSelection = true
        self.stagedIDs.removeAll()
        self.waitingForFirst = false
        self.work.startedOpening(song)
        return self.audio.head
      }
    }
    if startOpening != nil {
      openingClock.begin { [weak self] in
        guard let self, self.version == token, self.working, !self.audio.playing, opening.head == nil,
              self.pauseGeneration == pauseAtRequest, self.audio.lastSeek == seekToken,
              self.pendingSeek == nil, self.audio.head.playID == play else { return }
        let first = self.openingClock.candidate
        guard first != nil || self.work.opening?.selecting == true ||
              OpeningClock.requestsMusic(purpose) else { return }
        self.cancelSelection()
        if let prepared = first {
          let first = prepared.song
          self.automatic = true
          self.resumeOnSelection = true
          self.reserve = PlanningReserve()
          self.stagedIDs = [first.id]
          self.waitingForFirst = true
          self.output.enqueue([first],replace:true,start:true,prepared:prepared,protectMix:true,origin:play,
                              passageOrigin:anchors,openFromPause:play != nil,openingDone:{})
          self.lines.append(.init(listener:false,text:"Starting with " + first.title + " while I plan the next mix."))
        } else {
          self.lines.append(.init(listener:false,text:"The preparation time ran out before I chose a playable opening track. Nothing was started."))
        }
        self.persist()
      }
    }
    let turn = DJTurn(messages: lines, playing: audio.playing,
                      requestLimit: listenerTurn ? (limit > 0 ? limit : 12) : 8,
                      followUp: visit, canSchedule: scheduled == nil && !researchBudget.disabled && !work.failed,
                      research: researchBudget, previousResearch: previousResearch, spoken: voiceID != nil,
                      mixPreferences: mixPreferences.guidance,
                      mixFeedbackDue: !listenerTurn && mixPreferences.ask
                        ? mixFeedback.due(audio) : nil, spending: spending.metered ? spending : nil,
                      deckControl: { [weak self] command in
                        guard !Task.isCancelled, let self, self.version == token else {
                          return "Canceled · this turn ended."
                        }
                        return await self.output.performance(command,seek:seekToken,origin:opening.head?.playID ?? play,
                                                             expected:anchors,access:opening.access)
                      }, startOpening:startOpening, openingClock:startOpening == nil ? nil : openingClock, playbackReceipts: work.receipts, stems: stemJobs,
                      stemUpdates: { [weak self] fresh in
                        guard let self, self.version == token, !Task.isCancelled, self.audio.playing,
                              self.audio.lastSeek == seekToken, self.audio.immediateTarget == nil else { return [] }
                        let windows = self.audio.coverage.stemWatches
                        return self.stemRevisits.updates(windows,freshOnly:fresh)
                      }, chat: mixChat, searches: djSearches,
                      playedSet: listenerTurn && mac ? setArchive.sets.first : nil, sampleBank: sampleBank,
                      inbox:inbox,reserveBars:reserve.target,
                      connection: voiceID == nil ? connection : nil, restartingRequest: restarting)
    let library = catalog
    let prompt = lines.filter(\.listener).suffix(16).map(\.text)
    let memo = notes
    let plan = setPlan
    let allowance = playbackClipSeconds
    let placement = audio.mixPoints
    let past = history.map(\.trackID)
    let current = audio.head.song
    let recent = Set(past.suffix(min(20, max(0, library.songs.count - 4)))).union(recentRejected)
    let lastReply = lines.last(where: { !$0.listener })?.text ?? ""
    let head = audio.head
    let queue = audio.upcoming
    var excluded = unplayable
    if let id = current?.id { excluded.insert(id) }
    let requestedFromPause = listenerTurn && !audio.playing && head.playID != nil
    if !requestedFromPause, let id = head.incoming?.id, !head.mix.isEmpty { excluded.insert(id) }
    if !listenerTurn && visit == nil { lastRefill = head.playID }
    let lastHeard = history.last?.id
    selectionTask = Task {
      defer {
        // Queued after any accepted passage or audition on the same producer.
        // Also runs on failure, cancellation and a reply without more tracks.
        if let play = opening.reservedPlay { output.finishOpening(play) }
        if token == version {
          openingClock.finish()
          activeVisit = nil
          listenerInbox = nil
          // A message may arrive while the last response or the replacement
          // deck is in flight. Commit valid work, then answer it exactly once.
          if inbox?.hasPending == true && !Task.isCancelled {
            self.plan(replace:false,listenerTurn:true,mac:mac)
          }
        }
        memoryRevision &+= 1
      }
      do {
        let pick = try await director.select(
          catalog: library, instructions: prompt, notes: memo, history: past, current: current,
          excluded: excluded, recent: recent, playback: head, queued: queue,
          listenerTurn: listenerTurn, lastReply: lastReply, setPlan: plan, clipSeconds: allowance, mixPoints: true,
          placement: placement, dj: turn)
        guard token == version, !Task.isCancelled else { return }
        if let draft = pick.setNotes {
          conversations.playback.end("Set notes")
          work.finish(outcome: "Set notes")
          working = false
          exportNotes(draft)
          return
        }
        let head = opening.head ?? head
        let anchors = opening.access.snapshot ?? anchors
        let requestedFromPause = opening.head == nil && requestedFromPause
        // Keep the existing successor ready until the new one is playable.
        // A slow request can span a handover. Reconcile against the live decks
        // again after opening a replacement, before changing any queue state.
        let change = pick.queueAction ?? (replace && opening.head == nil ? .replace : .append)
        let choices = pick.songs(in: library)
        @MainActor func liveQueue() -> DirectedQueue {
          let heard = history.reversed().prefix { $0.id != lastHeard }.map(\.trackID)
          return DirectedQueue(choices, action: change, immediate: pick.timing == .now,
            origin: head.playID, state: audio,
            paused: pauseGeneration != pauseAtRequest || pendingSeek != nil || audio.lastSeek != seekToken,
            unavailable: unplayable.union(heard), requestedFromPause: requestedFromPause)
        }
        var update = liveQueue()
        var prepared: MixDeck?
        if let candidate = update.replacement {
          work.preparingAudio()
          prepared = try await Task.detached(priority: .userInitiated) { try MixDeck(candidate) }.value
          guard token == version, !Task.isCancelled else { return }
          update = liveQueue()
        }
        conversations.playback.end(pick.replyOnly ? "Done" : pick.ids.isEmpty ? "No match" : "Selection complete")
        if work.opening != nil, let first = update.songs.first, !pick.replyOnly,
           (audio.head.song == nil || update.opensFromPause), pauseGeneration == pauseAtRequest {
          work.expectOpening(first.id,play:prepared?.song.id == first.id ? prepared?.playID : nil)
        }
        work.finish(pick, queued: update.songs)
        working = false
        if let memoryIssue = pick.memoryIssue { issue = memoryIssue }
        if let notes = pick.connectionNotes { catalog.graph.apply(notes) }
        notes = pick.notes
        if let nextPlan = pick.setPlan { setPlan = nextPlan }
        let repeated = (!listenerTurn || inbox?.lastPost != nil)
          && lines.suffix(5).contains { !$0.listener && $0.text == pick.reason }
        if (!pick.reason.isEmpty && !repeated) || pick.beatportTrack != nil {
          mixChat.recordsSinceMessage = 0
          lines.append(.init(listener: false, text: pick.reason, sources: pick.sources,
                             beatportTrack: pick.beatportTrack))
        }
        if listenerTurn {
          mixPreferences.suggest(pick.suggestedMixPreferences, basedOn: turn.mixPreferences)
        } else if let question = pick.mixQuestion, mixPreferences.ask,
                  audio.head.playID == head.playID, mixFeedback.due(audio) != nil {
          if !pick.reason.contains(question) { lines.append(.init(listener: false, text: question)) }
          mixChat.recordsSinceMessage = 0
          mixFeedback.asked()
        }
        persist()
        if update.opensFromPause { reserve = PlanningReserve() }
        if let bars = pick.reserveBars { reserve.set(bars) }
        if visit != nil, let update = pick.activity { previousResearch = update }
        if let followUp = pick.followUp, automatic || !update.songs.isEmpty {
          caughtUpOn = nil
          scheduleResearch(followUp)
        } else if visit != nil && scheduled == nil {
          if pick.caughtUp {
            caughtUpOn = head.playID
          } else if !spending.metered {
            // The DJ can specify any delay. A missing check_back no longer
            // silently ends the session or spins an immediate paid loop.
            scheduleResearch(.ongoing, delay: 60)
          }
        }
        if pick.replyOnly || update.songs.isEmpty {
          if !pick.mixIntents.isEmpty || !pick.passages.isEmpty {
            // Reuse the same deck identity, timing and active-blend checks as a refill.
            output.enqueue([], replace: false, intents: pick.mixIntents, origin: head.playID, auditions: pick.auditions,
                           passages: pick.passages, passageOrigin:anchors)
          } else if !pick.auditions.isEmpty {
            output.useAuditions(pick.auditions, origin: head.playID)
          }
          if listenerTurn, pauseGeneration == pauseAtRequest, audio.head.playID == head.playID {
            switch pick.transport {
            case .pause where audio.playing: toggle()
            case .resume where !audio.playing && audio.head.song != nil: toggle()
            case .skip where audio.head.song != nil: skip()
            default: break
            }
          }
          // A refill that cannot find music must not trigger another paid
          // request on each output callback. A chat answer leaves radio alone.
          if !listenerTurn, visit == nil, audio.upcoming.isEmpty, audio.head.playID == head.playID {
            automatic = false
          }
          return
        }
        automatic = true
        localRoute = nil
        lastPlayToLoad = nil
        resumeDirectedPlay = nil
        if listenerTurn {
          resumeOnSelection = pauseGeneration == pauseAtRequest && (audio.playing || audio.head.song == nil || update.immediate)
        }
        if update.replace { stagedIDs.removeAll() }
        stagedIDs.formUnion(update.songs.map(\.id))
        waitingForFirst = true
        output.enqueue(
          update.songs, replace: update.replace,
          start: (resumeOnSelection || update.immediate) && pauseGeneration == pauseAtRequest,
          mixNowFrom: update.immediate ? current?.id : nil, prepared: prepared, protectMix: true,
          intents: pick.mixIntents, origin: head.playID, auditions: pick.auditions, passages: pick.passages,
          passageOrigin:anchors, openFromPause:update.opensFromPause)
      } catch is CancellationError {
        guard token == version else { return }
        conversations.playback.end("Playback changed")
        work.finish(outcome:"Playback changed")
        working = false
      } catch is DJSpending.Exhausted {
        guard token == version, !Task.isCancelled else { return }
        conversations.playback.end("Hourly budget reached")
        work.finish(outcome: "Hourly budget reached")
        working = false
        if listenerTurn {
          issue = DJSpending.Exhausted().localizedDescription
        } else if visit == nil { localRefill() }
      } catch {
        guard token == version, !Task.isCancelled else { return }
        conversations.playback.end("Request failed")
        work.finish(outcome: "Request failed")
        if visit != nil { work.failed = true }
        working = false
        if !listenerTurn && visit == nil { automatic = false }
        issue = error.localizedDescription
      }
    }
  }
}
