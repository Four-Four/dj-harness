import Foundation

extension Diagnostics {
  static func checkLibraryDiscovery(_ first: Song, _ second: Song, root: URL) throws {
    let records = root.appendingPathComponent("search-records")
    try FileManager.default.createDirectory(at: records, withIntermediateDirectories: false)
    func writeRecord(for song: Song, energy: Double, regions: [Object]) throws {
      let audio: Object = ["version": 12, "energy": energy, "vocalRegions": regions]
      let record: Object = ["version": 3, "record": ["intelligence": audio]]
      try JSONSerialization.data(withJSONObject: record).write(
        to: TrackInspection.recordURL(song.url, in: records)!)
    }
    var driving = first
    driving.title = "Slow Signal (Vocal Mix)"
    driving.artist = "Écho"
    driving.genre = "Ambient"
    driving.year = 2021
    try writeRecord(for: driving, energy: 0.95, regions: [["start": 0, "end": driving.duration]])
    var quiet = second
    quiet.title = "Slow Signal"
    quiet.artist = "Écho"
    quiet.label = "Small Hours"
    quiet.genre = "Deep Ambient"
    quiet.myTags = ["Reading", "Réading"]
    quiet.year = 2022
    quiet.playCount = 0
    try writeRecord(for: quiet, energy: 0.15, regions: [])
    let filler = (0..<9998).map { i in
      var song = Song(
        id: "f-\(i)", title: "Session \(i)", artist: "Resident \(i % 70)",
        genre: "Ambient", url: first.url)
      song.year = i.isMultiple(of: 10) ? nil : 2020
      song.label = "Label \(i % 15)"
      song.playCount = 5
      return song
    }
    let clock = ContinuousClock()
    let start = clock.now
    var catalog = Catalog(filler + [driving, quiet])
    catalog.sound = try LibrarySoundIndex.load([driving, quiet], records: records)
    let ready = clock.now
    let alternatives: Object = ["artist": ["echo", "Unowned artist"], "title": "slow signal"]
    let named = catalog.rankedPage(alternatives, excluding: [])
    try require(
      named.rows.map(\.id) == [quiet.id, driving.id], "exact recording beats the alternate mix")
    let request: Object = [
      "genre": "ambient", "year_min": 2020,
      "sound": ["energy": 0.15, "vocal_fraction": 0.0], "limit": 4,
    ]
    let page = catalog.rankedPage(request, excluding: [])
    let finished = clock.now
    try require(
      page.rows.first?.id == quiet.id && page.total == 9000,
      "study brief retrieves the last recording from the full eligible catalog")
    let payload = page.response(catalog: catalog)
    let row = (payload["tracks"] as? [Object])?.first
    try require(
      payload["next_offset"] as? Int == 4
        && (row?["measured_sound"] as? [String: Double])?["vocal_fraction"] == 0,
      "page reports the next offset and measured instrumental evidence")
    try require(catalog.sound.counts["energy"] == 2, "coverage counts measured tracks")
    var narrow = request
    narrow["limit"] = 1
    let explorers = catalog.rankedPage(narrow, excluding: [driving.id])
    try require(
      explorers.fullyMeasured == 1 && explorers.toInspect.count == 4
        && explorers.toInspect.allSatisfy { catalog.sound.byID[$0.id] == nil },
      "thin audio coverage also offers eligible unmeasured recordings to inspect")
    let strict: Object = ["sound_max": ["vocal_fraction": 0, "energy": 0.2]]
    try require(
      catalog.rankedPage(strict, excluding: []).rows.map(\.id) == [quiet.id]
        && catalog.rankedPage(strict, excluding: [quiet.id]).total == 0,
      "strict sound limits exclude unknowns and unavailable candidates")
    let alternate = catalog.rankedPage(
      ["genre": "ambient", "sound": ["energy": 0.95, "vocal_fraction": 1]], excluding: [])
    try require(
      alternate.rows.first?.id == driving.id, "opposite sound brief changes top recording")
    let browse: Object = ["field": "tag", "matching": "read", "genre": "ambient", "year_min": 2020]
    let value = (catalog.browse(browse, excluding: [])["values"] as? [Object])?.first
    try require(
      value?["name"] as? String == "Reading" && value?["tracks"] as? Int == 1
        && catalog.browse(browse, excluding: [quiet.id])["distinct_values"] as? Int == 0,
      "conditional dictionary counts each eligible track once")
    let uncommon = catalog.browse(["field": "label", "matching": "hours"], excluding: [])
    try require(
      (uncommon["values"] as? [Object])?.first?["name"] as? String == "Small Hours",
      "rare labels outside the initial summary are discoverable")
    let firstPage = catalog.rankedPage(["genre": "ambient"], excluding: [])
    let secondPage = catalog.rankedPage(["genre": "ambient", "offset": 20], excluding: [])
    try require(
      Set(firstPage.rows.map(\.artist)).count == 20
        && Set(firstPage.rows.map(\.id)).isDisjoint(with: secondPage.rows.map(\.id)),
      "diverse, non-overlapping pages")
    try require(
      catalog.rankedPage(["order_by": "least_played"], excluding: []).rows.first?.id == quiet.id,
      "known zero plays sorts before missing play count")
    print(
      "10,000-track discovery check: built index in \(start.duration(to: ready)), ran named and sound searches in \(ready.duration(to: finished))."
    )
  }
}
