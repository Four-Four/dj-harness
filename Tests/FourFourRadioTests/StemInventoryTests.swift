// SPDX-License-Identifier: MIT
import Foundation
import Testing
@testable import FourFourRadio

struct StemInventoryTests {
  /// Optional read-only exercise on a library with completed separations.
  /// No database key, audio export or writes to the actual analysis directory.
  @Test(.enabled(if:ProcessInfo.processInfo.environment["DJ_CHECK_STEM_LIBRARY"] != nil))
  func localStemPhrases() async throws {
    struct Locations: Decodable { let locators: [String:Location] }
    struct Location: Decodable { let audio: RadioAnalysisCache.FileVersion }
    struct Header: Decodable { let source: PassageIndex.Source }
    let dir = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["DJ_CHECK_STEM_LIBRARY"]))
    let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:local) }
    let file = dir.appendingPathComponent("measurements.plist")
    let source = try #require(RadioAnalysisCache.read(Locations.self,from:file,maxBytes:64_000_000))
    var bpm = [UInt64:Double]()
    let plists = try FileManager.default.contentsOfDirectory(at:dir.appendingPathComponent("Passages-v1"),includingPropertiesForKeys:nil)
    for plist in plists where plist.pathExtension == "plist" {
      guard let header = RadioAnalysisCache.read(Header.self,from:plist,maxBytes:4_000_000),
            let text = header.source.tempo.split(separator:"|").first, let tempo = Double(text),
            (40...300).contains(tempo) else { continue }
      bpm[header.source.audio.inode] = tempo
    }
    let started = Date()
    var songs = [Song]()
    for (path,locator) in source.locators.sorted(by:{ $0.key < $1.key }) {
      let url = URL(fileURLWithPath:path)
      guard url.isFileURL, PassageIndex.local(url),
            let current = RadioAnalysisCache.FileVersion(url), current.matchesAtSamePath(locator.audio),
            StemSet.best(url)?.spec == .bs else { continue }
      let id = String(songs.count)
      songs.append(Song(id:id,title:"Recording "+id,bpm:bpm[current.inode],url:url))
    }
    print("Stem inventory lookup · \(Date().timeIntervalSince(started))s")
    let library = Catalog(songs)
    for song in songs { _ = try library.passageIndex.load(song,cache:nil,cachedOnly:true) }
    print("Stem inventory · \(source.locators.count) locations · \(library.passageIndex.prepared.count) ready · \(songs.filter { $0.bpm != nil }.count) with tempo")
    #expect(!songs.isEmpty && library.passageIndex.prepared.count == songs.count)
    for lane in ["drums","vocals","piano"] {
      let search = try StemSearch.parse(["stem":lane,"bars":2,"bpm":125],known:{ _ in false })
      let t = Date()
      let result = try search.search(library,active:[:],cache:local)
      let read = Date()
      let again = try search.search(library,active:[:],cache:local)
      let finish = Date()
      #expect(try Director.json(result) == Director.json(again))
      let rows = try #require(result["sources"] as? [Object])
      var weak = 0, elapsed = [Double](), total = 0, skipped = 0
      var sequenceTimes = [Double]()
      for row in rows {
        let id = try #require(row["id"] as? String)
        let song = try #require(library.byID[id])
        let cue = try #require(row["cue_seconds"] as? Double)
        let seconds = try #require(row["end_seconds"] as? Double)-cue
        let key = try #require(row["stem_set"] as? String)
        let cut = try RadioSample.read(song,name:"Check",stem:lane,start:cue,seconds:seconds,stemSet:key,allowSilence:true)
        let db = try #require(cut.levelReport["rms_dbfs"] as? Double)
        let estimate = try #require(row["rms_dbfs"] as? Double)
        if db < -40 { weak += 1 }
        #expect(cut.peak > 0 && abs(estimate-db) < 6)
        // Benchmark the same selected stem in RAM. No catalogue changes,
        // audio export, network requests or persistent sampler entries.
        guard let bpm = song.bpm, (40...300).contains(bpm), seconds >= 480/bpm-0.01 else { continue }
        let begin = Date()
        let studio = PassageStudio()
        let response = try await studio.beatCuts(song,name:"Check",start:cue,beats:8,slice:0.5,stem:lane,set:key)
        elapsed.append(Date().timeIntervalSince(begin))
        let batch = try #require(try JSONSerialization.jsonObject(with:Data(response.utf8)) as? Object)
        let set = try #require(batch["slice_set"] as? String)
        let silent = batch["skipped_silent_slices"] as? [Int] ?? []
        let cuts = studio.bank.saved
        #expect(cuts.count+silent.count == 16)
        #expect(cuts.allSatisfy { $0.stem_set == key && $0.sourceBeats == 0.5 && $0.slice?.set == set })
        total += cuts.count
        skipped += silent.count
        let order = (1...16).map { silent.contains($0) ? 0 : $0 }
        let edit: Object = ["name":lane,"sound":set,"order":order]
        let mark = Date()
        _ = try await studio.groovebox(["name":"In order","beats":8,"bpm":125,"lanes":[edit]],library:library,active:[:])
        sequenceTimes.append(Date().timeIntervalSince(mark))
        let pattern = try #require(studio.bank.saved.last)
        let played = try #require(studio.pads[pattern.key])
        #expect(played.frames.count == 184320 && played.peak > 0 && played.peak <= 0.88)
        #expect(pattern.trackIDs == [id])
        if lane == "drums" {
          let rhythm = try RadioSample.read(song,name:"Drums",stem:lane,start:cue,seconds:480/bpm,stemSet:key,sourceBeats:8)
          studio.pads[rhythm.cut.key] = rhythm
          let voices = [("low","kick"),("high","hat")]
          let lanes: [Object] = voices.map { band,voice in
            ["name":band,"sound":voice,"groove":["key":rhythm.cut.key,"band":band]]
          }
          let request: Object = ["name":"Timing","beats":8,"bpm":125,"lanes":lanes]
          let start = Date()
          _ = try await studio.groovebox(request,library:library,active:[:])
          let ms = Int((Date().timeIntervalSince(start)*1000).rounded())
          let kit = try #require(studio.bank.saved.last)
          let loop = try #require(kit.loop)
          let hits = loop.lanes.map { $0.hits?.count ?? 0 }
          #expect(kit.trackIDs.isEmpty && hits.count == 2 && hits.allSatisfy { (1...64).contains($0) })
          #expect(studio.pads[kit.key]?.frames.count == 184320)
          var explicit = request
          explicit["lanes"] = try loop.lanes.map { lane -> Object in
            let notes = try JSONSerialization.jsonObject(with:JSONEncoder().encode(lane.hits))
            return ["name":lane.name,"sound":lane.sound,"hits":notes]
          }
          let bytes = try [request,explicit].map { try Director.json($0).utf8.count }
          print("Stem groove · low/high hits \(hits) · render ms \(ms) · reference/explicit bytes \(bytes)")
        }
      }
      if !elapsed.isEmpty {
        let ms = elapsed.sorted().map { Int(($0*1000).rounded()) }
        print("Stem pattern · \(lane) · 8 beats at 125 BPM · render ms \(sequenceTimes.sorted().map { Int(($0*1000).rounded()) })")
        print("Stem slices · \(lane) · \(ms.count) batches · \(total) pads · \(skipped) silent · ms \(ms)")
      }
      print("Stem page · \(lane) · \(result["candidate_tracks"] ?? 0) candidates · \(result["tracks_checked"] ?? 0) checked · \(rows.count) cues · \(weak) below −40 dBFS · \(read.timeIntervalSince(t))s · cached \(finish.timeIntervalSince(read))s")
    }
  }
}
