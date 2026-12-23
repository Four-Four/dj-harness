import Foundation
import CryptoKit

struct PlayedTrack: Identifiable, Codable {
  struct Introduction: Codable, Equatable {
    let presenter: String
    let text: String
    let lineup: RadioLineup?

    init(_ text: String, lineup: RadioLineup) {
      self.lineup = lineup
      presenter = lineup.presenter.name
      self.text = DJNote.plainText(text)
    }

    init(from decoder: Decoder) throws {
      let fields = try decoder.container(keyedBy: CodingKeys.self)
      lineup = try? fields.decode(RadioLineup.self, forKey: .lineup)
      presenter = try fields.decode(String.self, forKey: .presenter)
      text = DJNote.plainText(try fields.decode(String.self, forKey: .text))
    }

    init?(preparedFor song: Song, after previous: String? = nil) {
      guard let note = song.djNote, note.fits(after: previous), let lineup = note.lineup, let text = note.text else { return nil }
      self.init(text, lineup: lineup)
    }
  }

  let id: UUID
  let trackID: String
  var title: String?
  var artist: String?
  let playedAt: Date?
  var introduction: Introduction?
  var resumePosition: Double?
  var directed: Bool?

  init(_ song: Song, at date: Date, id: UUID, introduction: Introduction? = nil) {
    self.id = id
    trackID = song.id
    title = song.title
    artist = song.artist
    playedAt = date
    self.introduction = introduction
  }

  init(from decoder: Decoder) throws {
    // Older station journals stored just the library ID for each play.
    if let oldID = try? decoder.singleValueContainer().decode(String.self) {
      id = UUID()
      trackID = oldID
      title = nil
      artist = nil
      playedAt = nil
      return
    }
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    id = try fields.decode(UUID.self, forKey: .id)
    trackID = try fields.decode(String.self, forKey: .trackID)
    title = try fields.decodeIfPresent(String.self, forKey: .title)
    artist = try fields.decodeIfPresent(String.self, forKey: .artist)
    playedAt = try fields.decodeIfPresent(Date.self, forKey: .playedAt)
    introduction = try fields.decodeIfPresent(Introduction.self, forKey: .introduction)
    resumePosition = try fields.decodeIfPresent(Double.self, forKey: .resumePosition)
    directed = try fields.decodeIfPresent(Bool.self, forKey: .directed)
  }

  func libraryTrack(in catalog: Catalog) -> Song? {
    guard let song = catalog.byID[trackID],
      title == nil || (title == song.title && artist == song.artist)
    else { return nil }
    return song
  }
}

// History keeps 100 plays. Keep the last introduction for each recording that ages
// out, so model requests only need to read the particular recordings they return.
// UserDefaults permits reads and writes from different threads.
struct IntroductionArchive: @unchecked Sendable {
  let defaults: UserDefaults
  private let prefix = "dj.previous."

  private func key(_ id: String, _ title: String, _ artist: String) -> String {
    let parts = [id, title, artist].map { String($0.utf8.count) + ":" + $0 }.joined()
    return prefix + Data(SHA256.hash(data: Data(parts.utf8))).base64EncodedString()
  }
  func remember(_ entry: PlayedTrack) {
    guard let note = entry.introduction, let title = entry.title, let artist = entry.artist,
          let data = try? JSONEncoder().encode(note) else { return }
    defaults.set(data, forKey: key(entry.trackID, title, artist))
  }
  func previous(for song: Song) -> PlayedTrack.Introduction? {
    guard let data = defaults.data(forKey: key(song.id, song.title, song.artist)) else { return nil }
    return try? JSONDecoder().decode(PlayedTrack.Introduction.self, from: data)
  }
  func clear() {
    for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
      defaults.removeObject(forKey: key)
    }
  }
}
