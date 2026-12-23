import Foundation
import FourFourSQLCipher
import RadioDatabase
import Testing
@testable import FourFourRadio

struct DatabaseTests {
  @Test func onlyTheSuppliedKeyOpensAnEncryptedLibraryAndQueriesCannotWrite() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".db")
    defer { try? FileManager.default.removeItem(at: file) }
    let key = UUID().uuidString
    let fixture = PassageTests()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let track = try fixture.tone("Test", 88)
    let path = track.url.path.replacingOccurrences(of: "'", with: "''")
    do {
      var handle: OpaquePointer?
      try #require(ff_sqlite3_open(file.path, &handle) == SQLITE_OK)
      defer { ff_sqlite3_close(handle) }
      let status = key.withCString { ff_sqlite3_key(handle, $0, Int32(key.utf8.count)) }
      try #require(status == SQLITE_OK)
      let sql = """
        CREATE TABLE djmdContent (ID, Title, FileNameL, ArtistID, AlbumID, GenreID, KeyID, LabelID,
          BPM, Length, ReleaseDate, ReleaseYear, FolderPath, AnalysisDataPath, ImagePath, Rating, rb_local_deleted);
        CREATE TABLE djmdArtist (ID, Name);
        CREATE TABLE djmdAlbum (ID, Name);
        CREATE TABLE djmdGenre (ID, Name);
        CREATE TABLE djmdKey (ID, ScaleName);
        CREATE TABLE djmdLabel (ID, Name);
        CREATE TABLE djmdSongPlaylist (ContentID, PlaylistID, rb_local_deleted);
        CREATE TABLE djmdPlaylist (ID, Name, rb_local_deleted);
        INSERT INTO djmdContent (ID, Title, ArtistID, BPM, Length, FolderPath) VALUES (7, 'Test', 1, 12350, 30, '\(path)');
        INSERT INTO djmdArtist VALUES (1, 'DJ');
        INSERT INTO djmdPlaylist VALUES (1, 'House', 0);
        INSERT INTO djmdSongPlaylist VALUES (7, 1, 0);
        """
      try #require(ff_sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
    }
    let original = try Data(contentsOf: file)
    for invalid in ["", "wrong", key + "\0"] {
      #expect(throws: (any Error).self) { try SQLCipherConnection(databaseURL: file, key: invalid) }
    }
    let connection = try SQLCipherConnection(databaseURL: file, key: key)
    let catalog = try LibraryReader.collection(connection, at: file, cloud: nil)
    let imported = try #require(catalog.byID["rb-7"])
    #expect(imported.artist == "DJ" && imported.bpm == 123.5)
    #expect(imported.playlists == ["House"] && imported.title == "Test")
    #expect(try connection.rows("SELECT name FROM djmdPlaylist") == [["House"]])
    for query in ["DELETE FROM djmdPlaylist", "PRAGMA query_only=OFF", "SELECT 1; SELECT 2"] {
      #expect(throws: (any Error).self) { try connection.rows(query) }
    }
    #expect(try Data(contentsOf: file) == original)
  }
}
