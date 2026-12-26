import AVFoundation
import CryptoKit
import Foundation
import RadioBackend
import RadioDatabase

typealias Object = [String: Any]

struct PlayerIssue: LocalizedError {
  let errorDescription: String?
  let isInvalidDescription: Bool
  let transientConnection: Bool
  init(_ message: String, isInvalidDescription: Bool = false, transientConnection: Bool = false) {
    errorDescription = message
    self.isInvalidDescription = isInvalidDescription
    self.transientConnection = transientConnection
  }
}

struct Song: Identifiable, Sendable {
  let id: String
  var title: String
  var artist = ""
  var album = ""
  var genre = ""
  var key = ""
  var bpm: Double?
  var year: Int?
  var duration = 0.0
  var playlists: [String] = []
  var label = ""
  var rating = 0
  var remixer = ""
  var composer = ""
  var playCount: Int?
  var myTags: [String] = []
  var url: URL
  var tempoMarks: [(time: Double, bpm: Double, beat: Int)] = []
  var analysis: URL?
  var artwork: URL?
  var djNote: DJNote?
  var handover: RadioHandover = .automatic
  var mixIntent = MixIntent()

  var djSummary: Object {
    var row: Object = ["id": id, "title": title, "artist": artist, "duration_seconds": Int(duration)]
    row["genre"] = genre.nonempty
    row["key"] = key.nonempty
    row["bpm"] = bpm
    row["release_year"] = year
    return row
  }

  var metadata: Object {
    var row: Object = [
      "id": id, "title": title, "artist": artist, "album": album,
      "genre": genre, "key": key, "duration_seconds": Int(duration),
      "playlists": Array(playlists.prefix(12)), "label": label, "rating": rating,
    ]
    row["release_year"] = year
    row["bpm"] = bpm
    if !remixer.isEmpty { row["remixer"] = remixer }
    if !composer.isEmpty { row["composer"] = composer }
    if !myTags.isEmpty { row["user_tags"] = Array(myTags.prefix(32)) }
    row["rekordbox_play_count"] = playCount
    return row
  }
}

struct Catalog: Sendable {
  var djSummary: Object {
    ["playable": songs.count, "request_only": material.count, "with_release_year": index.dated,
     "common_genres": index.popular[.genre, default: []].prefix(8).map(\.json),
     "connections": ["indexed": graph.count, "sampled": graph.sampled, "model_reviewed": graph.interpreted]]
  }
  let songs: [Song]
  let byID: [String: Song]
  let unavailable: Int
  var analysisCache: RadioAnalysisCache? {
    memoryURL.map { .forLibrary($0.deletingPathExtension().lastPathComponent) }
  }
  let memoryURL: URL?
  let passageIndex = PassageIndex()
  let index: LibraryIndex
  var sound = LibrarySoundIndex()
  var graph = MusicGraph()
  private var introductionArchive: IntroductionArchive?
  private var previousIntroductions: [String: PlayedTrack.Introduction] = [:]

  func previousIntroduction(for song: Song) -> PlayedTrack.Introduction? {
    previousIntroductions[song.id] ?? introductionArchive?.previous(for: song)
  }

  func withIntroductions(from history: [PlayedTrack], excluding play: UUID? = nil,
                         archive: IntroductionArchive? = nil) -> Self {
    var snapshot = self
    snapshot.introductionArchive = archive
    snapshot.previousIntroductions = [:]
    for entry in history where entry.id != play {
      if let note = entry.introduction, entry.libraryTrack(in: self) != nil {
        snapshot.previousIntroductions[entry.trackID] = note
      }
    }
    return snapshot
  }

  init(_ songs: [Song], unavailable: Int = 0, memoryURL: URL? = nil) {
    self.memoryURL = memoryURL
    self.songs = songs
    self.index = LibraryIndex(songs)
    self.unavailable = unavailable
    byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
  }

}

enum LibraryReader {
  static let sourceLabel = "rekordbox database or XML"
  static let suggestedName = "master.db"
  static let audioExtensions: Set<String> = [
    "mp3", "aac", "m4a", "wav", "aif", "aiff", "flac", "alac", "caf",
  ]
  static var defaultDatabase: URL? {
    let home = FileManager.default.homeDirectoryForCurrentUser
    return [
      "Library/Pioneer/rekordbox/master.db",
      "Library/Application Support/Pioneer/rekordbox/master.db",
    ]
    .map { home.appendingPathComponent($0) }.first {
      FileManager.default.fileExists(atPath: $0.path)
    }
  }
  static func rekordbox(_ url: URL, cloud: URL?) throws -> Catalog {
    if url.pathExtension.lowercased() == "xml" { return try readXML(url) }
    let db = try SQLCipherConnection(databaseURL: url, key: KeyStore.databaseKey())
    return try collection(db, at: url, cloud: cloud)
  }

  static func collection(_ db: SQLCipherConnection, at url: URL, cloud: URL?) throws -> Catalog {
    let columns = Set(try db.rows("PRAGMA table_info(djmdContent)").map { $0[1].lowercased() })
    func artistCredit(_ column: String) -> String {
      columns.contains(column.lowercased())
        ? "(SELECT Name FROM djmdArtist WHERE ID=c." + column + ")" : "NULL"
    }
    let plays = columns.contains("djplaycount") ? "c.DJPlayCount" : "NULL"
    let tracks = try db.rows(
      """
      SELECT c.ID,COALESCE(NULLIF(c.Title,''),c.FileNameL),ar.Name,al.Name,g.Name,k.ScaleName,
             c.BPM,c.Length,c.ReleaseDate,c.ReleaseYear,c.FolderPath,c.FileNameL,c.AnalysisDataPath,
             c.ImagePath,lb.Name,c.Rating,\(artistCredit("RemixerID")),\(artistCredit("ComposerID")),\(plays)
      FROM djmdContent c LEFT JOIN djmdArtist ar ON ar.ID=c.ArtistID
      LEFT JOIN djmdAlbum al ON al.ID=c.AlbumID LEFT JOIN djmdGenre g ON g.ID=c.GenreID
      LEFT JOIN djmdKey k ON k.ID=c.KeyID LEFT JOIN djmdLabel lb ON lb.ID=c.LabelID
      WHERE COALESCE(c.rb_local_deleted,0)=0
      """)
    let memberships = try db.rows(
      """
      SELECT s.ContentID,p.Name FROM djmdSongPlaylist s JOIN djmdPlaylist p ON p.ID=s.PlaylistID
      WHERE COALESCE(s.rb_local_deleted,0)=0 AND COALESCE(p.rb_local_deleted,0)=0
      """)
    let lists = Dictionary(grouping: memberships, by: { $0[0] })
    let tagRows =
      (try? db.rows(
        """
        SELECT sm.ContentID,mt.Name FROM djmdSongMyTag sm JOIN djmdMyTag mt ON mt.ID=sm.MyTagID
        WHERE COALESCE(sm.rb_local_deleted,0)=0 AND COALESCE(mt.rb_local_deleted,0)=0 AND mt.Name <> ''
        """)) ?? []
    let tags = Dictionary(grouping: tagRows, by: { $0[0] })
    let bases = cloud.map(LibraryPaths.cloudContentBases) ?? []
    let share = url.deletingLastPathComponent().appendingPathComponent("share")
    var songs: [Song] = []
    for row in tracks {
      try Task.checkCancellation()
      let path = LibraryPaths.resolvedPath(
        folderPath: row[10], fileName: row[11], cloudContentBaseURLs: bases)
      guard path.hasPrefix("/"),
        audioExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased()),
        FileManager.default.isReadableFile(atPath: path)
      else { continue }
      let file = URL(fileURLWithPath: path)
      var song = Song(
        id: "rb-" + row[0], title: row[1], artist: row[2], album: row[3], genre: row[4],
        key: row[5], url: file)
      let tempo = (Double(row[6]) ?? 0) / 100
      if (20...400).contains(tempo) { song.bpm = tempo }
      song.duration = Double(row[7]) ?? 0
      song.year = [String(row[8].prefix(4)), row[9]].compactMap(Int.init).first {
        (1900...2099).contains($0)
      }
      song.label = row[14]
      song.rating = Int(row[15]) ?? 0
      song.remixer = row[16]
      song.composer = row[17]
      song.playCount = Int(row[18])
      song.myTags = Array(Set(tags[row[0], default: []].map { $0[1] })).sorted()
      song.playlists = Array(Set(lists[row[0], default: []].map { $0[1] })).sorted()
      let rel = row[12].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      if rel.uppercased().hasPrefix("PIONEER/USBANLZ/"), !rel.contains("..") {
        song.analysis = share.appendingPathComponent(rel)
      }
      let art = LibraryPaths.resolvedArtworkPath(row[13], databaseURL: url)
      if !art.isEmpty { song.artwork = URL(fileURLWithPath: art) }
      songs.append(song)
    }
    return Catalog(
      songs.shuffled(), unavailable: tracks.count - songs.count,
      memoryURL: MusicMemory.location(for: url))
  }

  static func folder(_ root: URL) async throws -> Catalog {
    guard
      let entries = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles, .skipsPackageDescendants])
    else { throw PlayerIssue("Cannot read this folder.") }
    // Enumerate on one task and bound file opens independently of library size.
    // Pull the next path only when one of the readers finishes.
    let songs = try await withThrowingTaskGroup(of: Song?.self) { jobs in
      var result = [Song]()
      var busy = 0
      while let url = entries.nextObject() as? URL {
        try Task.checkCancellation()
        if url.pathExtension.lowercased() == "stems" { entries.skipDescendants(); continue }
        guard audioExtensions.contains(url.pathExtension.lowercased()),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
        if busy == 4 {
          if let row = try await jobs.next(), let song = row { result.append(song) }
          busy -= 1
        }
        jobs.addTask { try await readSong(url) }
        busy += 1
      }
      for try await row in jobs { if let song = row { result.append(song) } }
      return result
    }
    try Task.checkCancellation()
    return Catalog(songs.shuffled(), memoryURL: MusicMemory.location(for: root))
  }

  private static func readSong(_ url: URL) async throws -> Song? {
    try Task.checkCancellation()
    let asset = AVURLAsset(url: url)
    let seconds = (try? await asset.load(.duration).seconds) ?? 0
    guard seconds.isFinite, seconds > 0 else { return nil }
    let digest = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8)).prefix(12).map {
      String(format: "%02x", $0)
    }.joined()
    var song = Song(
      id: "file-" + digest, title: url.deletingPathExtension().lastPathComponent,
      duration: seconds, url: url)
    for tag in (try? await asset.load(.metadata)) ?? [] {
      let id = tag.identifier?.rawValue ?? ""
      // Skip artwork and binary payloads before asking AVFoundation for strings.
      guard tag.commonKey != .commonKeyArtwork,
            let value = try? await tag.load(.stringValue), !value.isEmpty else { continue }
      switch tag.commonKey {
      case .commonKeyTitle: song.title = value
      case .commonKeyArtist: song.artist = value
      case .commonKeyAlbumName: song.album = value
      default:
        if id.contains("TCON") || id.contains("gen") { song.genre = value }
        if id.contains("TBPM") || id.contains("tmpo") { song.bpm = Double(value) }
        if id.contains("TKEY") { song.key = value }
        if id.contains("TPE4") { song.remixer = value }
        if id.contains("TCOM") || id.contains("wrt") { song.composer = value }
        if ["TYER", "TDRC", "TDRL", "day"].contains(where: id.contains) {
          song.year = Int(value.prefix(4))
        }
      }
    }
    try Task.checkCancellation()
    return song
  }
}
