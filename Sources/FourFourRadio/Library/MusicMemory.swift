import CryptoKit
import Foundation
import SQLite3

struct MusicNote: Codable, Identifiable, Sendable {
  let key: String
  let text: String
  let source: String
  let tags: [String]
  let trackIDs: [String]
  enum CodingKeys: String, CodingKey {
    case key, text, source, tags
    case trackIDs = "track_ids"
  }
  var id: String { key }
  var json: Object {
    ["key": key, "text": text, "source": source, "tags": tags, "track_ids": trackIDs]
  }

  // Keep the same definition as connectionNotes(). A listening comparison
  // can cover exactly two recordings without suggesting a play order.
  var isPairing: Bool {
    trackIDs.count == 2 && tags.contains { $0.lowercased() == "play-next" }
  }

  static func pairKey(_ from: String, _ to: String) -> String {
    let digest = SHA256.hash(data: Data((from + "\u{0}" + to).utf8)).prefix(10)
    return "Pair · " + digest.map { String(format: "%02x", $0) }.joined()
  }

  var isListeningPriority: Bool {
    tags.contains { tag in
      let value = tag.lowercased()
      return value == "preserve" || value == "listening" || value == "recording-review"
    }
  }
}

struct PlaybackNotes: Sendable {
  enum Scope { case queue, candidates, presenter }
  var recordings: [MusicNote] = []
  var pairings: [MusicNote] = []

  // A comparison may cover several tracks. Send its source and full text
  // once, including when the director later inspects the same tracks.
  @discardableResult
  func add(to context: inout Object, excluding sent: Set<String> = [], compact: Bool = false) -> Set<String> {
    let notes = recordings.filter { !sent.contains($0.key) }
    let pairs = pairings.filter { !sent.contains($0.key) }
    if !notes.isEmpty {
      context["recording_notes"] = notes.map { note -> Object in
        guard compact else { return note.json }
        var row: Object = ["key": note.key, "track_ids": note.trackIDs, "excerpt": String(note.text.prefix(220)),
                           "source": String(note.source.prefix(145))]
        if note.tags.contains("set-review") { row["tags"] = note.tags }
        return row
      }
    }
    if !pairs.isEmpty {
      context["pairing_suggestions"] = pairs.map {
        ["from": $0.trackIDs[0], "to": $0.trackIDs[1],
         "reason": compact ? String($0.text.prefix(180)) : $0.text,
         "source": compact ? String($0.source.prefix(80)) : $0.source]
      }
    }
    return Set((notes + pairs).map(\.key))
  }
}

// One connection per selection or notebook read. Atomic upserts preserve unrelated notes
// if two instances of the player share a library. The model supplies data to bound parameters.
final class MusicMemory {
  static func location(for library: URL) -> URL {
    let path = library.standardizedFileURL.resolvingSymlinksInPath().path
    let name = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(RadioIdentity.folder + "/Music Memory", isDirectory: true)
      .appendingPathComponent(name + ".sqlite")
  }

  private var db: OpaquePointer?
  init(_ url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    guard
      sqlite3_open_v2(
        url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        == SQLITE_OK
    else {
      let error = failure()
      sqlite3_close(db)
      db = nil
      throw error
    }
    sqlite3_busy_timeout(db, 1500)
    let version = try rows("PRAGMA user_version").first
    guard version == "0" || version == "1" else {
      throw PlayerIssue("Unsupported music memory format.")
    }
    if version == "0" {
      try transaction {
        try rows(
          "CREATE TABLE IF NOT EXISTS notes (key TEXT PRIMARY KEY COLLATE NOCASE, payload TEXT NOT NULL, searchable TEXT NOT NULL, updated REAL NOT NULL)"
        )
        try rows("CREATE INDEX IF NOT EXISTS recent_notes ON notes(updated DESC, key)")
        try rows(
          "CREATE TABLE IF NOT EXISTS track_notes (key TEXT COLLATE NOCASE, track TEXT, PRIMARY KEY(key, track))"
        )
        try rows("CREATE INDEX IF NOT EXISTS notes_by_track ON track_notes(track, key)")
        try rows(
          "INSERT OR IGNORE INTO track_notes(key,track) SELECT n.key,j.value FROM notes n, json_each(n.payload,'$.track_ids') j"
        )
        try rows("PRAGMA user_version = 1")
      }
    }
  }
  deinit { sqlite3_close(db) }

  func count() throws -> Int { Int(try rows("SELECT count(*) FROM notes").first ?? "") ?? 0 }

  // A handover is an observation, never a recommendation. Keep the two
  // directions independent and retain one summary per pair.
  func recordMix(from: String, to: String, style: String, finish: Double, checks: String? = nil) throws {
    guard from != to, finish.isFinite, finish > 0 else { return }
    try rows("""
      CREATE TABLE IF NOT EXISTS played_mixes_v1 (
        src TEXT, dst TEXT, plays INTEGER, style TEXT, finish REAL, updated REAL, PRIMARY KEY(src,dst))
      """)
    let stamp = String(Date().timeIntervalSince1970)
    try rows("""
      INSERT INTO played_mixes_v1 VALUES(?,?,1,?,?,?)
      ON CONFLICT(src,dst) DO UPDATE SET plays=plays+1, style=excluded.style,
        finish=excluded.finish, updated=excluded.updated
      """, [from,to,style,String(finish),stamp])
    if let checks {
      try rows("CREATE TABLE IF NOT EXISTS played_checks_v1(src TEXT,dst TEXT,stamp REAL,summary TEXT,PRIMARY KEY(src,dst))")
      try rows("INSERT OR REPLACE INTO played_checks_v1 VALUES(?,?,?,?)",[from,to,stamp,checks])
    }
  }

  func playedChecks(_ from: String, _ to: String) throws -> Object? {
    guard try !rows("SELECT 1 FROM sqlite_master WHERE name='played_checks_v1'").isEmpty,
          let encoded = try rows("""
          SELECT c.summary FROM played_checks_v1 c JOIN played_mixes_v1 m ON m.src=c.src AND m.dst=c.dst
          WHERE c.src=? AND c.dst=? AND c.stamp=m.updated
          """,[from,to]).first else { return nil }
    return try JSONSerialization.jsonObject(with:Data(encoded.utf8)) as? Object
  }

  func pastMixes(from: String, to: String? = nil) throws -> [Object] {
    guard try !rows("SELECT 1 FROM sqlite_master WHERE type='table' AND name='played_mixes_v1'").isEmpty else { return [] }
    let filter = to == nil ? "" : " AND dst=?"
    let matches = try rows("""
      SELECT json_object('from',src,'to',dst,'plays',plays,'style',style,'last_finish_seconds',round(finish,1))
      FROM played_mixes_v1 WHERE src=? \(filter) ORDER BY updated DESC LIMIT 4
      """, [from] + (to.map { [$0] } ?? []))
    return try matches.compactMap { raw -> Object? in
      guard var row = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object,
            let target = row["to"] as? String else { return nil }
      row["presented_measurement"] = try playedChecks(from,target)
      // Include the warning before the DJ chooses the record, even when the
      // original recommendation is still one of the highest ranked matches.
      if let review = try rows("""
        SELECT n.payload FROM track_notes a JOIN track_notes b ON a.key=b.key JOIN notes n ON n.key=a.key
        WHERE a.track=? AND b.track=? AND n.key GLOB 'Review · *'
        ORDER BY n.updated DESC
        """, [from,target]).lazy.compactMap({ try? JSONDecoder().decode(MusicNote.self, from: Data($0.utf8)) })
        .first(where: { $0.tags.contains("set-review") && $0.trackIDs.starts(with: [from,target]) }) {
        row["set_review"] = ["kind":review.tags.last ?? "note","excerpt":String(review.text.prefix(220))]
      }
      return row
    }
  }

  // Separate from searchable music notes. Playback can read the guide, but
  // neither recall_notes nor a similarly named save_note can access the handoff.
  struct Guidance: Codable, Sendable, Equatable {
    let analysis: String
    let playback: String?
  }

  func guidance() throws -> Guidance? {
    guard try !rows("SELECT 1 FROM sqlite_master WHERE type='table' AND name='director_guidance_v1'").isEmpty,
          let text = try rows("SELECT payload FROM director_guidance_v1 WHERE id=1").first else { return nil }
    return try JSONDecoder().decode(Guidance.self, from: Data(text.utf8))
  }

  // Keep the listener's assessment separate from in-progress handovers,
  // searchable track notes, the playback guide and application preferences.
  func analysisReview() throws -> LibraryExploration.Review? {
    guard try !rows("SELECT 1 FROM sqlite_master WHERE type='table' AND name='analysis_review_v1'").isEmpty,
          let json = try rows("SELECT payload FROM analysis_review_v1 WHERE id=1").first else { return nil }
    return try JSONDecoder().decode(LibraryExploration.Review.self, from: Data(json.utf8))
  }

  func saveReview(_ review: LibraryExploration.Review) throws {
    let payload = String(decoding: try JSONEncoder().encode(review), as: UTF8.self)
    try transaction {
      try rows("CREATE TABLE IF NOT EXISTS analysis_review_v1 (id INTEGER PRIMARY KEY, payload TEXT NOT NULL)")
      try rows("INSERT OR REPLACE INTO analysis_review_v1(id,payload) VALUES(1,?)", [payload])
    }
  }

  func attachedNotes() throws -> [MusicNote] {
    let decoder = JSONDecoder()
    return try rows("SELECT payload FROM notes WHERE key IN (SELECT key FROM track_notes)")
      .compactMap { try? decoder.decode(MusicNote.self, from: Data($0.utf8)) }
  }

  // Track committed changes independently of the model's prose. A new sequence
  // on replacement prevents a second session from acknowledging a later edit.
  struct Change: Decodable, Sendable {
    let sequence: Int64
    let legacy: Int
    let note: MusicNote
  }

  private var ownChanges = Set<Int64>()

  func prepareExploration() throws {
    try transaction {
      guard try rows("SELECT 1 FROM sqlite_master WHERE type='table' AND name='analysis_changes_v1'").isEmpty
      else { return }
      try rows("""
        CREATE TABLE analysis_changes_v1 (
          sequence INTEGER PRIMARY KEY AUTOINCREMENT, key TEXT UNIQUE COLLATE NOCASE NOT NULL,
          legacy INTEGER NOT NULL DEFAULT 0)
        """)
      // Build 58 did not record a boundary. Expose a recent window explicitly
      // labelled as possibly overlapping, without guessing from model text.
      try rows("""
        INSERT INTO analysis_changes_v1(key,legacy)
        SELECT key,1 FROM notes WHERE key GLOB 'Pair · *' OR key GLOB 'Director · *'
        ORDER BY updated DESC, key LIMIT 64
        """)
    }
  }

  func pendingCount() throws -> Int {
    guard try !rows("SELECT 1 FROM sqlite_master WHERE type='table' AND name='analysis_changes_v1'").isEmpty
    else { return 0 }
    return Int(try rows("SELECT count(*) FROM analysis_changes_v1 WHERE legacy=0").first ?? "") ?? 0
  }

  func analysisChanges() throws -> [Change] {
    let decoder = JSONDecoder()
    return try rows("""
      SELECT json_object('sequence', c.sequence, 'legacy', c.legacy, 'note', json(n.payload))
      FROM analysis_changes_v1 c JOIN notes n ON c.key=n.key
      ORDER BY c.legacy, n.updated DESC, c.sequence DESC
      """).map { try decoder.decode(Change.self, from: Data($0.utf8)) }
  }

  func saveHandoff(analysis: String, playback: String?, acknowledging seen: Set<Int64> = []) throws {
    try transaction {
      try rows("CREATE TABLE IF NOT EXISTS director_guidance_v1 (id INTEGER PRIMARY KEY, payload TEXT NOT NULL)")
      let current = try guidance()
      let next = Guidance(analysis: analysis, playback: playback ?? current?.playback)
      let payload = String(decoding: try JSONEncoder().encode(next), as: UTF8.self)
      try rows("""
        INSERT INTO director_guidance_v1(id,payload) VALUES(1,?)
        ON CONFLICT(id) DO UPDATE SET payload=excluded.payload
        """, [payload])
      for sequence in seen.union(ownChanges) {
        try rows("DELETE FROM analysis_changes_v1 WHERE sequence=?", [String(sequence)])
      }
    }
    ownChanges.removeAll()
  }

  // A single batch of pairs can otherwise bury every named notebook topic.
  func recentTopics(limit: Int = 6) throws -> [MusicNote] {
    let found = try rows("""
      SELECT payload FROM notes WHERE NOT EXISTS
        (SELECT 1 FROM json_each(payload, '$.tags') WHERE value = 'play-next' COLLATE NOCASE)
      ORDER BY updated DESC, key LIMIT ?
      """, [String(limit)])
    let decoder = JSONDecoder()
    return try found.map { try decoder.decode(MusicNote.self, from: Data($0.utf8)) }
  }

  // A note can mention multiple records for any reason. Only an explicitly
  // tagged, ordered pair is a recommendation to play the second after the first.
  func connectionNotes() throws -> [MusicNote] {
    let saved = try rows("""
      SELECT payload FROM notes WHERE json_array_length(payload, '$.track_ids') = 2
        AND EXISTS (SELECT 1 FROM json_each(payload, '$.tags') WHERE value = 'play-next' COLLATE NOCASE)
      ORDER BY updated, key
      """)
    let decoder = JSONDecoder()
    return saved.compactMap { try? decoder.decode(MusicNote.self, from: Data($0.utf8)) }
  }

  private func prepareProfiles() throws {
    try rows("CREATE TABLE IF NOT EXISTS recording_profiles_v1 (track TEXT PRIMARY KEY, payload TEXT NOT NULL)")
  }

  // Keep the ledger separate from profiles. A charged response can be unusable,
  // and changing a recording must not erase usage already incurred.
  private func prepareUsage() throws {
    try rows("CREATE TABLE IF NOT EXISTS description_usage_v1 (id INTEGER PRIMARY KEY, payload TEXT NOT NULL)")
  }

  func recordUsage(_ entry: DescriptionUsage) throws {
    try prepareUsage()
    let payload = String(decoding: try JSONEncoder().encode(entry), as: UTF8.self)
    try rows("INSERT INTO description_usage_v1(payload) VALUES(?)", [payload])
  }

  func openingTimes(_ starts: [Date], profile: OpeningPlan.Profile) throws -> [Double] {
    let decoder = JSONDecoder()
    let data = try rows("SELECT payload FROM description_usage_v1 ORDER BY id DESC LIMIT 5000")
    let samples = try data.compactMap { payload -> DescriptionUsage? in
      try Task.checkCancellation()
      return try? decoder.decode(DescriptionUsage.self,from:Data(payload.utf8))
    }
    return OpeningPlan.historical(starts:starts,rows:samples,profile:profile)
  }

  func descriptionTotals() throws -> DescriptionTotals {
    try prepareUsage()
    var total = DescriptionTotals()
    let decoder = JSONDecoder()
    for payload in try rows("SELECT payload FROM description_usage_v1 ORDER BY id") {
      try Task.checkCancellation()
      total.add(try decoder.decode(DescriptionUsage.self, from: Data(payload.utf8)))
    }
    return total
  }

  func profiles(for catalog: Catalog) throws -> [String: RecordingProfile] {
    try prepareProfiles()
    let decoder = JSONDecoder()
    var result = [String: RecordingProfile]()
    for raw in try rows("SELECT payload FROM recording_profiles_v1") {
      try Task.checkCancellation()
      guard let saved = try? decoder.decode(RecordingProfile.self, from: Data(raw.utf8)),
            let song = catalog.byID[saved.id], let profile = saved.validated(for: song)
      else { continue }
      result[saved.id] = profile
    }
    return result
  }

  // Merge the two independent passes inside the write transaction, including work
  // completed by another window or process since this batch started.
  func saveProfiles(_ batch: [RecordingProfile], for catalog: Catalog) throws -> Int {
    try prepareProfiles()
    var saved = 0
    try transaction {
      for var profile in batch {
        try Task.checkCancellation()
        guard let song = catalog.byID[profile.id], profile.validated(for: song) != nil else { continue }
        if let raw = try rows("SELECT payload FROM recording_profiles_v1 WHERE track = ?", [profile.id]).first,
           let stored = try? JSONDecoder().decode(RecordingProfile.self, from: Data(raw.utf8)),
           let current = stored.validated(for: song) {
          profile.excerpts = profile.excerpts ?? current.excerpts
          profile.interpretation = profile.interpretation ?? current.interpretation
          profile.audioComparison = profile.audioComparison ?? current.audioComparison
        }
        let payload = String(decoding: try JSONEncoder().encode(profile), as: UTF8.self)
        try rows("""
          INSERT INTO recording_profiles_v1(track,payload) VALUES(?,?)
          ON CONFLICT(track) DO UPDATE SET payload=excluded.payload
          """, [profile.id, payload])
        saved += 1
      }
    }
    return saved
  }

  func save(_ args: Object, known: Set<String>, analysis: Bool = false) throws -> String {
    func string(_ name: String) -> String {
      (args[name] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let key = string("key")
    let text = string("text")
    let source = string("source")
    let tags = args["tags"] as? [String] ?? []
    let ids = args["track_ids"] as? [String] ?? []
    guard (1...160).contains(key.count), (1...3000).contains(text.count),
      (1...1000).contains(source.count),
      tags.count <= 24, tags.allSatisfy({ (1...100).contains($0.count) }),
      ids.count <= 12, ids.allSatisfy(known.contains)
    else {
      throw PlayerIssue(
        "Use a key (1–160 characters), text (1–3000), a source (1–1000), up to 24 short tags and up to 12 known track IDs."
      )
    }
    let note = MusicNote(key: key, text: text, source: source, tags: tags, trackIDs: ids)
    var sequence: Int64?
    try transaction { sequence = try write(note, analysis: analysis) }
    if let sequence { ownChanges.insert(sequence) }
    return key
  }

  // Caller owns the transaction. A set review commits the notes and the
  // corresponding playback checkpoints together, including deliberate skips.
  private func write(_ note: MusicNote, analysis: Bool) throws -> Int64? {
    let payload = String(decoding: try JSONEncoder().encode(note), as: UTF8.self)
    let searchable = librarySearchText(([note.key, note.text, note.source] + note.tags).joined(separator: " "))
    try rows("""
      INSERT INTO notes(key,payload,searchable,updated) VALUES(?,?,?,?)
      ON CONFLICT(key) DO UPDATE SET payload=excluded.payload, searchable=excluded.searchable, updated=excluded.updated
      """, [note.key, payload, searchable, String(Date().timeIntervalSince1970)])
    try rows("DELETE FROM track_notes WHERE key = ?", [note.key])
    for id in Set(note.trackIDs) { try rows("INSERT INTO track_notes(key,track) VALUES(?,?)", [note.key, id]) }
    guard analysis else { return nil }
    try rows("INSERT OR REPLACE INTO analysis_changes_v1(key) VALUES(?)", [note.key])
    return sqlite3_last_insert_rowid(db)
  }

  // Automatic playback context has different budgets from a notebook page.
  // Look up only the requested tracks, then apply limits after separating pairs.
  func playbackNotes(tracks: [String], scope: PlaybackNotes.Scope) throws -> PlaybackNotes {
    var unique = Set<String>()
    let ids = tracks.filter { unique.insert($0).inserted }
    guard !ids.isEmpty else { return PlaybackNotes() }
    let recordingLimit: Int, pairLimit: Int
    switch scope {
    case .queue: (recordingLimit, pairLimit) = (max(4, ids.count), 4)
    case .candidates: (recordingLimit, pairLimit) = (4, 2)
    case .presenter: (recordingLimit, pairLimit) = (2, 1)
    }
    let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
    let found = try rows("""
      SELECT payload FROM notes
      WHERE key IN (SELECT key FROM track_notes WHERE track IN (\(placeholders)))
      ORDER BY updated DESC, key
      """, ids)
    let decoder = JSONDecoder()
    let notes = found.compactMap { try? decoder.decode(MusicNote.self, from: Data($0.utf8)) }
    let observations = notes.filter { note in
      if note.tags.contains("audition") {
        return scope == .queue && zip(tracks, tracks.dropFirst()).contains { note.trackIDs == [$0, $1] }
      }
      return !note.isPairing
    }
    // Keep a warning or an alternate arrangement beside the proposed handoff.
    let relevant = observations.filter { note in
      scope == .queue && note.tags.contains("set-review") &&
        zip(tracks, tracks.dropFirst()).contains { Array(note.trackIDs.prefix(2)) == [$0, $1] }
    }
    let other = observations.filter { note in !relevant.contains { $0.key == note.key } }
    let ranked = relevant + other.filter(\.isListeningPriority) + other.filter { !$0.isListeningPriority }
    let byTrack = ids.map { id in Array(ranked.lazy.filter { $0.trackIDs.contains(id) }.prefix(2)) }

    var result = PlaybackNotes()
    var selected = Set<String>()
    // Give each recording a first slot before any gets a second.
    for rank in 0..<2 {
      for matches in byTrack where matches.count > rank && result.recordings.count < recordingLimit {
        let note = matches[rank]
        if selected.insert(note.key).inserted { result.recordings.append(note) }
      }
    }

    let pairs = notes.filter(\.isPairing)
    // Only the queue has an order. A saved A → B never implies B → A.
    if scope == .queue {
      for (from, to) in zip(tracks, tracks.dropFirst()) where result.pairings.count < pairLimit {
        if let pair = pairs.first(where: { $0.trackIDs == [from, to] }),
           selected.insert(pair.key).inserted { result.pairings.append(pair) }
      }
    }
    for outgoing in [true, false] {
      for pair in pairs where unique.contains(pair.trackIDs[0]) == outgoing {
        if result.pairings.count == pairLimit { return result }
        if selected.insert(pair.key).inserted { result.pairings.append(pair) }
      }
    }
    return result
  }

  func recall(query: String = "", tracks: [String] = [], offset: Int = 0, limit: Int = 8) throws
    -> [MusicNote]
  {
    var conditions: [String] = []
    var values: [String] = []
    for word in librarySearchText(query).split(separator: " ").prefix(32) {
      conditions.append("instr(searchable, ?) > 0")
      values.append(String(word))
    }
    if !tracks.isEmpty {
      let ids = tracks.prefix(32)
      let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
      conditions.append(
        "key IN (SELECT key FROM track_notes WHERE track IN (" + placeholders + "))")
      values += ids
    }
    let clause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
    let found = try rows(
      "SELECT payload FROM notes" + clause + " ORDER BY updated DESC, key LIMIT ? OFFSET ?",
      values + [String(limit), String(max(0, offset))])
    return try found.map { try JSONDecoder().decode(MusicNote.self, from: Data($0.utf8)) }
  }

  private func transaction(_ changes: () throws -> Void) throws {
    try rows("BEGIN IMMEDIATE")
    do {
      try changes()
      try rows("COMMIT")
    } catch {
      _ = try? rows("ROLLBACK")
      throw error
    }
  }

  @discardableResult private func rows(_ sql: String, _ values: [String] = []) throws -> [String] {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
    defer { sqlite3_finalize(statement) }
    for (index, value) in values.enumerated() {
      let status = sqlite3_bind_text(
        statement, Int32(index + 1), value, Int32(value.utf8.count),
        unsafeBitCast(-1, to: sqlite3_destructor_type.self))
      guard status == SQLITE_OK else { throw failure() }
    }
    var result: [String] = []
    var status = sqlite3_step(statement)
    while status == SQLITE_ROW {
      if let text = sqlite3_column_text(statement, 0) { result.append(String(cString: text)) }
      status = sqlite3_step(statement)
    }
    guard status == SQLITE_DONE else { throw failure() }
    return result
  }

  private func failure() -> PlayerIssue {
    PlayerIssue(
      "Music memory: " + (sqlite3_errmsg(db).map { String(cString: $0) } ?? "database unavailable"))
  }
}

extension MusicMemory {
  // The existing handover table goes back further than the cue archive.
  // Rehearsals alone cannot create a candidate. A later performance reopens
  // only its own direction. Never use the global, mutable notebook timestamp.
  func reviewCandidates() throws -> [SetReview.Mix] {
    guard try !rows("SELECT 1 FROM sqlite_master WHERE type='table' AND name='played_mixes_v1'").isEmpty
    else { return [] }
    try rows("""
      CREATE TABLE IF NOT EXISTS reviewed_mixes_v1 (
        src TEXT, dst TEXT, plays INTEGER NOT NULL, decision TEXT NOT NULL, PRIMARY KEY(src,dst))
      """)
    return try rows("""
      SELECT json_object('from',m.src,'to',m.dst,'plays',m.plays,'style',m.style,'finish',m.finish,'time',m.updated)
      FROM played_mixes_v1 m LEFT JOIN reviewed_mixes_v1 r ON r.src=m.src AND r.dst=m.dst
      WHERE m.plays > coalesce(r.plays,0) AND EXISTS (
        SELECT 1 FROM track_notes a JOIN track_notes b ON a.key=b.key
        JOIN notes n ON n.key=a.key, json_each(n.payload,'$.tags') tag
        WHERE a.track=m.src AND b.track=m.dst AND tag.value IN ('listening','audition','listener-feedback','listener feedback')
          AND NOT EXISTS (SELECT 1 FROM json_each(n.payload,'$.tags') WHERE value IN ('set-review','play-next'))
          AND (NOT EXISTS (SELECT 1 FROM json_each(n.payload,'$.tags') WHERE value='audition')
            OR json_extract(n.payload,'$.source') GLOB 'DJ excerpt · Presented master *'
            OR json_extract(n.payload,'$.source') GLOB 'DJ excerpt · Passage rehearsal *'
            OR json_extract(n.payload,'$.source') GLOB 'DJ excerpt · Four-deck rehearsal *'
            OR (json_extract(n.payload,'$.track_ids[0]')=m.src AND json_extract(n.payload,'$.track_ids[1]')=m.dst)))
      ORDER BY m.updated DESC, m.src, m.dst
      """).map { try JSONDecoder().decode(SetReview.Mix.self, from: Data($0.utf8)) }
  }

  func jointNotes(_ mix: SetReview.Mix) throws -> [MusicNote] {
    try rows("""
      SELECT n.payload FROM track_notes a JOIN track_notes b ON a.key=b.key JOIN notes n ON n.key=a.key
      WHERE a.track=? AND b.track=? ORDER BY abs(n.updated-?) ASC, n.key
      """, [mix.from, mix.to, String(mix.time)]).map {
        try JSONDecoder().decode(MusicNote.self, from: Data($0.utf8))
      }
  }

  func commitReview(_ decisions: [SetReview.Decision]) throws -> SetReview.Result {
    try prepareExploration()
    var result = SetReview.Result()
    try transaction {
      for decision in decisions {
        try Task.checkCancellation()
        let mix = decision.mix
        let ids = [mix.from, mix.to]
        // Another window may have reviewed, replayed or annotated this pair
        // during inference. Preserve the newer version and every existing pair.
        guard try rows("""
          SELECT 1 FROM played_mixes_v1 m LEFT JOIN reviewed_mixes_v1 r ON m.src=r.src AND m.dst=r.dst
          WHERE m.src=? AND m.dst=? AND m.plays=? AND m.plays>coalesce(r.plays,0)
          """, ids + [String(mix.plays)]).first != nil else { continue }
        if var note = decision.note {
          let existing = try jointNotes(mix)
          guard let evidence = decision.evidence, existing.contains(where: {
            $0.key == evidence.key && $0.text == evidence.text && $0.trackIDs == evidence.trackIDs &&
              $0.source == evidence.source && $0.tags == evidence.tags
          }) else { continue }
          if note.isPairing, existing.contains(where: { $0.isPairing && $0.trackIDs == ids }) {
            note = MusicNote(key: decision.noteKey, text: note.text, source: note.source,
                             tags: ["set-review","technique"], trackIDs: ids)
          }
          // Keys are also available to save_note. Do not overwrite unrelated
          // user or model data even if a key was already in use.
          if try rows("SELECT 1 FROM notes WHERE key=?", [note.key]).isEmpty {
            _ = try write(note, analysis: true)
            result.saved.append(note)
          }
        }
        try rows("INSERT OR REPLACE INTO reviewed_mixes_v1(src,dst,plays,decision) VALUES(?,?,?,?)",
                 ids + [String(mix.plays), decision.kind.rawValue])
        result.checked += 1
      }
      try Task.checkCancellation()
    }
    return result
  }
}
