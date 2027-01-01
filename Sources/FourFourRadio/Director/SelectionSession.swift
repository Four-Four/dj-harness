// SPDX-License-Identifier: MIT
import Foundation

/// State for exactly one select call. The request loop owns this instance
/// exclusively. Tools run in reply order and never retain a live session.
final class SelectionSession {
  let director: Director
  let catalog: Catalog
  let history: [String]
  let excluded, recent, blocked, searchExcluded: Set<String>
  let listenerTurn, mixPoints: Bool
  let placement: MixPointStatus
  let dj: DJTurn?
  let studio: PassageStudio
  let limits: SelectionBudget
  let memory: MusicMemory?
  let start: Int
  let rotation = Int.random(in: 0..<Int.max)
  var compact: Bool { limits.spending != nil }
  var splitOpening: Bool { director.usesAstraCache && dj != nil }
  var review: RecordingReview? { dj?.recordingReview }
  var roundLimit: Int { limits.roundLimit }

  var current: Song?
  var playback: Playhead
  var queued: [Song]
  var activeByID: [String:Song]
  var onDeck: [String]
  var opened = false
  var openingSecondsLeft: Double?
  var pausedSelection: Bool
  var requested: RadioMaterial?
  var seen: Set<String>
  var unavailable: Set<String> { excluded.union(recent).union(onDeck) }

  var memoryIssue: String?
  var noteCount: Int
  var changedNotes = false
  var context: Object = [:]
  var brief = ""
  var turns = [Object]()
  var clipBudget: Int
  var webAvailable: Bool
  var suppliedNotes = Set<String>()
  var research: LibraryExploration.Session?
  var searchCount = 0
  var previews = TransitionPreview()
  var auditions: [String: TransitionTake] = [:]
  var delivered: [String: TransitionTake] = [:]
  // Keep all choices selectable, but retain at most four stereo renders.
  var recentTakes: [String] = []
  var returnedConflicts = Set<String>()
  var loopIDs = Set<String>()
  var missingToolCall = false
  var askedForSuccessor = false
  var repeatedSearches = 0
  var previousSearches = [Data]()
  var inspected: [String: Object] = [:]
  var sources: [URL] = []
  var resumingServerTurn = false
  var displayed = 0
  var pendingClips = [AudioComparison.Passage]()
  var delivery = ToolDelivery()
  var usageTotal = DescriptionTotals()

  init(director: Director, catalog: Catalog, history: [String], current: Song?, excluded: Set<String>,
       recent: Set<String>, playback: Playhead, queued: [Song], listenerTurn: Bool, clipSeconds: Int,
       mixPoints: Bool, placement: MixPointStatus, dj: DJTurn?) {
    self.director = director
    self.catalog = catalog
    self.history = history
    self.current = current
    self.excluded = excluded
    self.recent = recent
    self.playback = playback
    self.queued = queued
    self.listenerTurn = listenerTurn
    self.mixPoints = mixPoints
    self.placement = placement
    self.dj = dj
    limits = SelectionBudget(dj:dj,listenerTurn:listenerTurn)
    webAvailable = director.web && dj?.recordingReview == nil
    do {
      memory = try catalog.memoryURL.map(MusicMemory.init)
    } catch {
      memory = nil
      memoryIssue = error.localizedDescription
    }
    noteCount = (try? memory?.count()) ?? 0
    pausedSelection = listenerTurn && dj?.playing == false && current != nil
    clipBudget = director.canSendClips ? max(0, clipSeconds) : 0
    let active = ([current].compactMap { $0 } + queued)
    activeByID = Dictionary(active.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    onDeck = active.map(\.id)
    blocked = excluded.union(catalog.material.keys)
    seen = Set(queued.map(\.id)).subtracting(blocked)
    searchExcluded = listenerTurn ? excluded : excluded.union(queued.map(\.id))
    // Rotate only tied results between tracks. Page order stays fixed throughout this selection.
    let anchor = current?.id ?? history.last
    start = catalog.songs.firstIndex { $0.id == anchor }.map { $0 + 1 } ?? 0
    studio = PassageStudio(chat:dj?.chat ?? MixChat(),bank:dj?.sampleBank ?? RadioSampleBank(),jobs:dj?.stems)
  }

  func djLibrary() throws -> LibraryExploration.Session {
    if let research { return research }
    let session = try LibraryExploration.Session(catalog, director: director,
      options: .init(audioSeconds: clipBudget), sharedMemory: memory)
    research = session
    return session
  }

  func remember(_ id: String, _ take: TransitionTake) {
    auditions[id] = take
    guard take.reference != nil else { return }
    recentTakes.removeAll { $0 == id }
    recentTakes.append(id)
    if recentTakes.count > 4 { auditions[recentTakes.removeFirst()]?.reference = nil }
  }

  func metadata(_ song: Song) -> Object {
    compact ? song.djSummary : catalog.modelMetadata(song)
  }

  func addNotes(_ ids: [String], to result: inout Object, scope: PlaybackNotes.Scope) {
    guard noteCount > 0, let memory, !ids.isEmpty else { return }
    do {
      let saved = try memory.playbackNotes(tracks: ids, scope: scope)
      let added = saved.add(to: &result, excluding: suppliedNotes, compact: compact)
      suppliedNotes.formUnion(added)
    } catch { memoryIssue = error.localizedDescription }
  }

  func trackResults(_ data: Object) throws -> String {
    var result = data
    if splitOpening {
      AstraPrompt.packTracks(&result, fields: ["tracks", "additional_candidates_to_inspect", "eligible_tracks"])
    }
    return try Director.json(result)
  }
}
