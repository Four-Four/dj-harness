import Foundation
import Testing
@testable import FourFourRadio

struct PlaybackNotesTests {
  private func save(_ db: MusicMemory, _ key: String, _ ids: [String], _ tags: [String] = []) throws {
    _ = try db.save(["key": key, "text": "Observation \(key)", "source": "Fixture",
                     "track_ids": ids, "tags": tags], known: Set(ids))
  }

  @Test func eachRecordingKeepsItsOwnSlotAndSharedNotesAppearOnce() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try MusicMemory(dir.appendingPathComponent("notes.sqlite"))
    try save(db, "Versions", ["a", "b"], ["Preserve"])
    try save(db, "Break", ["c"], ["LISTENING"])
    try save(db, "Preference", ["d"])
    try save(db, "Quiet ending", ["e"])
    try save(db, "New info", ["f"])
    for i in 0..<6 { try save(db, "Newer \(i)", ["a", "c"]) }
    try save(db, "Elsewhere", ["other"], ["preserve"])
    try save(db, "Global", [])
    let tracks = ["a", "b", "a", "c", "d", "e", "f"]
    let result = try db.playbackNotes(tracks: tracks, scope: .queue)
    #expect(result.recordings.prefix(5).map(\.key) == ["Versions", "Break", "Preference", "Quiet ending", "New info"])
    #expect(result.recordings.count == 6)
    #expect(result.pairings.isEmpty)
    let candidates = try db.playbackNotes(tracks: tracks, scope: .candidates)
    #expect(candidates.recordings.count == 4)
    #expect(try db.playbackNotes(tracks: [], scope: .queue).recordings.isEmpty)
    #expect(try db.playbackNotes(tracks: ["missing"], scope: .presenter).recordings.isEmpty)
    try save(db, "Versions", ["other"], ["preserve"])
    #expect(try db.playbackNotes(tracks: ["b"], scope: .presenter).recordings.isEmpty)
  }

  @Test func automaticNotesStaySeparateFromNotebookPagination() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try MusicMemory(dir.appendingPathComponent("notes.sqlite"))
    try save(db, "Opening", ["a"])
    try save(db, "Middle", ["b"])
    try save(db, "Direction", ["a", "b"], ["play-next"])
    try save(db, "Reverse", ["b", "a"], ["play-next"])
    for i in 0..<9 { try save(db, "Suggestion \(i)", ["a", "x\(i)"], ["PLAY-NEXT"]) }
    let ids = ["a", "b"]
    let originalPage = try db.recall(tracks: ids, limit: 4)
    #expect(originalPage.count == 4 && originalPage.allSatisfy(\.isPairing))
    let queue = try db.playbackNotes(tracks: ids, scope: .queue)
    #expect(queue.recordings.map(\.key) == ["Opening", "Middle"])
    #expect(queue.pairings.count == 4 && queue.pairings.first?.key == "Direction")
    let reversed = try db.playbackNotes(tracks: ["b","a"], scope: .queue)
    #expect(reversed.pairings.first?.key == "Reverse")
    let presenter = try db.playbackNotes(tracks: ["a"], scope: .presenter)
    #expect(presenter.recordings.map(\.key) == ["Opening"] && presenter.pairings.count == 1)
    #expect(try db.recall(tracks: ids, limit: 4).map(\.key) == originalPage.map(\.key))
    #expect(try db.recall(tracks: ids, offset: 11).count == 2)
  }
}
