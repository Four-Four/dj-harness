import Foundation
import Testing

@testable import FourFourRadio

struct DiscJockeyTests {
  private func song(_ id: String) -> Song {
    Song(id: id, title: "Record " + id, url: URL(fileURLWithPath: "/fixture-private/" + id))
  }

  private func reply(_ object: Object, to request: URLRequest) throws -> (Data, URLResponse) {
    (try JSONSerialization.data(withJSONObject: object),
     HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
  }

  @Test func citationsAreRemovedBeforeValidationAndOnHistoryLoad() throws {
    let spoken = "I picked Live [Dub Mix] for its A<B sleeve."
    let marked = "<cite index='" + String(repeating: "1", count: 500) + "'>" + spoken + "</cite>"
    #expect(DJNote.spokenText(marked) == spoken)
    #expect(DJNote.spokenText(spoken, previous: marked) == nil)
    #expect(DJNote.spokenText("<cite title='I'>Their debut.</cite>") == nil)
    #expect(DJNote.plainText("I like &lt;cite index=&quot;2&quot;&gt;this&lt;/cite&gt; \u{E200}cite\u{E202}turn0search0\u{E201}.") == "I like this.")
    let stored = try JSONEncoder().encode(["presenter": "Past host", "text": marked])
    let note = try JSONDecoder().decode(PlayedTrack.Introduction.self, from: stored)
    #expect(note.presenter == "Past host" && note.text == spoken)
  }

  @Test func keepsEachIntroductionWithItsRecordingThroughAReorderedChoice() async throws {
    let offered = [song("a"), song("b"), song("c")]
    let catalog = Catalog(offered)
    var director = Director(provider: .anthropic, model: "fixture", key: "test", web: false)
    director.transport = { request in
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let messages = try #require(body["messages"] as? [Object])
      let context = try #require(messages.first?["content"] as? String)
      #expect(context.contains("John Peel") && context.contains("Local scenes"))
      let tools = try #require(body["tools"] as? [Object])
      let schema = try #require(tools.first { $0["name"] as? String == "choose_tracks" }?["input_schema"] as? Object)
      let serialized = try Director.json(schema)
      #expect(serialized.contains("presenter") && serialized.contains("specialty") && serialized.contains("guests"))
      #expect(context.contains("Our last record had a Rhodes solo."))
      var choice: Object = [
        "ids": ["b", "a", "c"], "reason": "Three records for this hour.", "notebook": "",
        "introductions": [
          ["id": "a", "text": #"I like the way <cite index="3-4">that piano</cite> leaves the bass alone."#,
           "after_id":"b", "why_this_track":"The piano answers the shuffle."],
          ["id": "c", "text": "This is a selection for the evening."],
          ["id": "b", "text": "There it is. That little shuffle gets me every time."],
          ["id": "other", "text": "I belong to a different recording."],
        ],
      ]
      let rows = try #require(choice["introductions"] as? [Object])
      choice["introductions"] = rows.map { row in
        let host = row["id"] as? String == "a" ? "María Verde" : "DJ さくら"
        return row.merging(RadioLineup.fixture(host, guests: ["Kei", "Em"]).context) { old, _ in old }
      }
      return try reply(["content": [["type": "tool_use", "name": "choose_tracks", "id": "pick",
                                     "input": choice]]], to: request)
    }
    let selected = try await director.select(catalog: catalog, instructions: ["Keep it loose"],
      notes: "", history: [], current: nil, excluded: [], queued: offered,
      recentPlays: [PlayedTrack(song("previous"), at:Date(), id:UUID(),
        introduction: .init("Our last record had a Rhodes solo.", lineup: .fixture("John Peel")))])
    #expect(Set(selected.introductions.keys) == ["a", "b"])
    let tracks = selected.songs(in: catalog)
    #expect(tracks.map(\.id) == ["b", "a", "c"])
    #expect(tracks.map { $0.djNote?.text } == [
      "There it is. That little shuffle gets me every time.",
      "I like the way that piano leaves the bass alone.", nil])
    #expect(tracks.map { $0.djNote?.lineup?.presenter.name } == ["DJ さくら", "María Verde", "DJ さくら"])
    #expect(tracks[1].djNote?.lineup?.guests.map(\.name) == ["Kei", "Em"])
    #expect(tracks[1].djNote?.trackReason == "The piano answers the shuffle.")
    #expect(PlayedTrack.Introduction(preparedFor:tracks[1], after:"b") != nil)
    #expect(PlayedTrack.Introduction(preparedFor:tracks[1], after:"c") == nil)
    #expect(catalog.byID["a"]?.djNote == nil)
  }

  @Test @MainActor func replayUsesTheLastIntroductionAfterHistoryRollsOverAndRelaunches() async throws {
    let name = "radio-introductions-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set(true, forKey: "folderMode")
    let output = Output()
    let station = Station(defaults: defaults, output: output)
    var record = song("a")
    let other = song("b")
    let old = "I came for the piano."
    let last = "I stayed for the Rhodes."
    func play(_ text: String) {
      record.djNote = DJNote(lineup: .fixture("John Peel"), text: text, selectionReason: "")
      let play = UUID()
      output.onPlayed?(play, record, Date())
    }
    play(old)
    play(last)
    for _ in 0..<100 { output.onPlayed?(UUID(), other, Date()) }
    #expect(station.history.allSatisfy { $0.trackID == other.id })
    let restored = Station(defaults: defaults)
    let archive = IntroductionArchive(defaults: defaults)
    let catalog = Catalog([record, other]).withIntroductions(from: restored.history, archive: archive)
    #expect(catalog.previousIntroduction(for: record)?.text == last)
    var unrelated = record
    unrelated.artist = "Different artist, same library ID"
    #expect(catalog.previousIntroduction(for: unrelated) == nil)
    let current = PlayedTrack(record, at: Date(), id: UUID(), introduction: .init("I just said this on this play.", lineup: .fixture("John Peel")))
    let snapshot = Catalog([record]).withIntroductions(from: [current], excluding: current.id, archive: archive)
    #expect(snapshot.previousIntroduction(for: record)?.text == last)
    let metadata = snapshot.modelMetadata(record)
    #expect(metadata["previous_dj_introduction"] as? [String: String] == ["presenter": "John Peel", "text": last])
    #expect(DJNote.spokenText("I STAYED for the Rhodes!", for: record, previous: last) == nil)
    restored.resetSession()
    #expect(archive.previous(for: record) == nil)
  }

  @Test func introductionsRequireShortFirstPersonSpokenText() {
    #expect(DJNote.spokenText("We’re staying here\nfor the drums.") == "We’re staying here for the drums.")
    #expect(DJNote.spokenText("Meanwhile, time for something else.") == nil)
    var record = song("a")
    record.title = "I Feel Love"
    #expect(DJNote.spokenText("I Feel Love is a classic US single.", for: record) == nil)
    #expect(DJNote.spokenText("I Feel Love still gives me chills.", for: record) != nil)
    #expect(DJNote.spokenText("I " + String(repeating: "a", count: 480)) == nil)
  }
}
