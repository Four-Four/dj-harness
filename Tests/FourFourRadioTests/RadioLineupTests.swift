import Foundation
import Testing
@testable import FourFourRadio

struct RadioLineupTests {
  @Test func validatesNamesAndEnforcesTheRoomLimitWithoutFillingEmptySeats() throws {
    let proposed = RadioLineup.fixture("Δelta", guests: ["", "https://example.org", "ΔELTA",
      "Sónar", "SONAR", "Quartet", "DJ Sea"] + (1...12).map { "Specialist \($0)" })
    let accepted = try #require(RadioLineup.parse(proposed.context, artist: "Quartet"))
    let speakers = accepted.participants(artist: "Quartet")
    #expect(speakers.count == 10 && Set(speakers.map(\.key)).count == 10)
    #expect(speakers.prefix(4).map(\.name) == ["Quartet", "Δelta", "Sónar", "DJ Sea"])
    #expect(accepted.guests.count == 8)
    let small = RadioLineup.fixture("Δelta", guests: ["Sónar"])
    #expect(RadioLineup.parse(small.context, artist: nil)?.participants(artist: nil).count == 2)
    #expect(RadioLineup.parse(["presenter": ["name": "Host"]], artist: nil) == nil)
    #expect(RadioLineup.parse(RadioLineup.fixture("  ").context, artist: nil) == nil)
    #expect(RadioLineup.parse(RadioLineup.fixture("Solo", guests: ["Solo"]).context, artist: "Solo") == nil)
  }
}
