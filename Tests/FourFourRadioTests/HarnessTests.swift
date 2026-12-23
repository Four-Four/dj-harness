import Foundation
import Testing
@testable import RadioBackend
@testable import FourFourRadio

struct HarnessTests {
  @Test func pausedRequestPlaysThePreparedDeckOnce() async throws {
    let fixture = PassageTests()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try await Diagnostics.checkQueuedRequest(fixture.tone("First", 50), fixture.tone("Next", 80))
  }

  @Test func folderReaderSkipsSidecarsAndPreservesDistinctRecordings() async throws {
    let fixture = PassageTests()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let original = try fixture.tone("A", 50)
    let files = FileManager.default
    let sidecars = fixture.root.appendingPathComponent("A.stems")
    try files.createDirectory(at: sidecars, withIntermediateDirectories: true)
    try files.copyItem(at: original.url, to: sidecars.appendingPathComponent("bass.caf"))
    for i in 1...9 { try files.linkItem(at: original.url, to: fixture.root.appendingPathComponent("\(i).caf")) }
    let catalog = try await LibraryReader.folder(fixture.root)
    #expect(catalog.songs.count == 10 && catalog.byID.count == 10)
    #expect(!catalog.songs.contains { $0.url.lastPathComponent == "bass.caf" })
  }

  @Test func xmlExportSuppliesLocalGridAndPlaylists() throws {
    let fixture = PassageTests()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let a = try fixture.tone("Musique été", 80)
    let xml = fixture.root.appendingPathComponent("music.xml")
    let text = """
    <DJ_PLAYLISTS><COLLECTION>
    <TRACK TrackID="7" Name="A &amp; B" Artist="P" Location="\(a.url.absoluteString)" TotalTime="22" AverageBpm="120">
    <TEMPO Inizio="0.25" Bpm="120" Battito="1"/><TEMPO Inizio="8.25" Bpm="125" Battito="1"/></TRACK>
    <TRACK TrackID="8" Location="https://example.invalid/music"/>
    </COLLECTION><PLAYLISTS><NODE Name="Night"><TRACK Key="7"/></NODE></PLAYLISTS></DJ_PLAYLISTS>
    """
    try Data(text.utf8).write(to: xml)
    let catalog = try LibraryReader.rekordbox(xml, cloud: nil)
    let song = try #require(catalog.byID["7"])
    #expect(catalog.unavailable == 1 && song.title == "A & B" && song.playlists == ["Night"])
    let beats = BeatAnalysis.grid(for: song)
    try #require(beats.count > 17)
    #expect(beats[16] == Beat(time: 8.25, bpm: 125, downbeat: true))
    try Data(("<!DOCTYPE doc>" + text).utf8).write(to: xml)
    #expect(throws: PlayerIssue.self) { try LibraryReader.rekordbox(xml, cloud: nil) }
  }

  @Test func missingDemucsAndSourceReplacementDoNotReuseStems() throws {
    let fixture = PassageTests()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let track = try fixture.tone("Original", 88)
    #expect(!StemSeparationService.validInstallation(fixture.root))
    let original = try #require(StemSeparationService.folder(for: track.url, in: fixture.root))
    let replacement = try fixture.tone("Replacement", 110)
    _ = try FileManager.default.replaceItemAt(track.url, withItemAt: replacement.url)
    let updated = try #require(StemSeparationService.folder(for: track.url, in: fixture.root))
    #expect(original != updated)
    let stems = track.url.deletingPathExtension().appendingPathExtension("stems")
    try FileManager.default.createDirectory(at: stems, withIntermediateDirectories: true)
    for name in ["bass", "drums", "instruments", "vocals"] {
      try FileManager.default.linkItem(at: track.url, to: stems.appendingPathComponent(name + ".wav"))
    }
    #expect(StemSeparationService.radioStems(for: track.url).count == 4)
  }


  @Test func productIdentityKeepsExistingAccountsAndMusicMemory() {
    #expect(RadioIdentity.title == "DJ Harness")
    #expect(RadioIdentity.namespace == "local.djharness")
    #expect(RadioIdentity.folder == "DJ Harness")
  }
}
