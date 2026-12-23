import Foundation

extension LibraryReader {
  static func readXML(_ url: URL) throws -> Catalog {
    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard url.isFileURL, url.pathExtension.lowercased() == "xml", (1...128_000_000).contains(size) else {
      throw PlayerIssue("Choose a rekordbox XML export or open a music folder.")
    }
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    guard data.range(of: Data("<!DOCTYPE".utf8)) == nil, !data.contains(0) else {
      throw PlayerIssue("Use a UTF-8 rekordbox export without document type declarations.")
    }
    let parser = XMLParser(data: data)
    let reader = CollectionReader()
    parser.delegate = reader
    parser.shouldResolveExternalEntities = false
    parser.externalEntityResolvingPolicy = .never
    let ok = parser.parse()
    try Task.checkCancellation()
    guard ok, reader.seen > 0 else { throw PlayerIssue("This file has no readable rekordbox collection.") }
    return Catalog(reader.songs, unavailable: reader.seen - reader.songs.count,
                   memoryURL: MusicMemory.location(for: url))
  }
}

/// Read the collection in one pass. Keep tempo changes as anchors. Only
/// expand them into beat times when inspecting or loading a specific track.
private final class CollectionReader: NSObject, XMLParserDelegate {
  var songs: [Song] = []
  var seen = 0
  private var active: Int?
  private var byID = [String: Int]()
  private var nodes = [String]()
  private var inCollection = false

  func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
              qualifiedName: String?, attributes a: [String: String]) {
    if Task.isCancelled { parser.abortParsing(); return }
    switch elementName {
    case "COLLECTION": inCollection = true
    case "NODE": nodes.append(a["Name"] ?? "")
    case "TRACK" where inCollection:
      seen += 1
      guard let id = a["TrackID"], !id.isEmpty, byID[id] == nil,
            let raw = a["Location"], let url = URL(string: raw), url.isFileURL,
            ["", "localhost"].contains(url.host?.lowercased() ?? ""),
            LibraryReader.audioExtensions.contains(url.pathExtension.lowercased()),
            FileManager.default.isReadableFile(atPath: url.path) else { return }
      let seconds = Double(a["TotalTime"] ?? "") ?? 0
      let bpm = Double(a["AverageBpm"] ?? "") ?? 0
      var song = Song(id: id, title: a["Name"] ?? url.deletingPathExtension().lastPathComponent,
        artist: a["Artist"] ?? "", album: a["Album"] ?? "", genre: a["Genre"] ?? "", key: a["Tonality"] ?? "",
        bpm: (40...300).contains(bpm) ? bpm : nil, year: Int(a["Year"] ?? ""),
        duration: (0...86400).contains(seconds) ? seconds : 0, url: url)
      song.label = a["Label"] ?? ""
      song.remixer = a["Remixer"] ?? ""
      song.composer = a["Composer"] ?? ""
      song.playCount = Int(a["PlayCount"] ?? "")
      active = songs.count
      byID[id] = active
      songs.append(song)
    case "TEMPO":
      guard let i = active, let t = Double(a["Inizio"] ?? ""), let bpm = Double(a["Bpm"] ?? ""),
            let beat = Int(a["Battito"] ?? ""), (1...4).contains(beat), (40...300).contains(bpm),
            t >= 0, t < min(songs[i].duration, 7200), t > (songs[i].tempoMarks.last?.time ?? -1) else { return }
      songs[i].tempoMarks.append((time: t, bpm: bpm, beat: beat))
    case "TRACK":
      if let id = a["Key"], let i = byID[id], let name = nodes.last, !name.isEmpty,
         !songs[i].playlists.contains(name) { songs[i].playlists.append(name) }
    default: break
    }
  }

  func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
    switch elementName {
    case "COLLECTION": inCollection = false
    case "TRACK": active = nil
    case "NODE": _ = nodes.popLast()
    default: break
    }
  }
}

extension BeatAnalysis {
  static func exportedGrid(_ song: Song) -> [Beat] {
    var grid = [Beat]()
    for (index, mark) in song.tempoMarks.enumerated() {
      let stop = index + 1 < song.tempoMarks.count ? song.tempoMarks[index+1].time : min(song.duration, 7200)
      var n = 0
      while mark.time + Double(n)*60/mark.bpm < stop - 0.03 {
        grid.append(Beat(time: mark.time + Double(n)*60/mark.bpm, bpm: mark.bpm,
                         downbeat: (mark.beat + n - 1).isMultiple(of: 4)))
        n += 1
      }
    }
    return grid
  }
}
