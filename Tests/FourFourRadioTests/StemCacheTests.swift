// SPDX-License-Identifier: MIT
import Foundation
import Testing
@testable import FourFourRadio

struct StemCacheTests {
  let fixture = PassageTests()
  var root: URL { fixture.root.resolvingSymlinksInPath().appendingPathComponent("cache") }
  let fm = FileManager.default

  func fingerprint(_ dir: URL) -> String { dir.deletingLastPathComponent().lastPathComponent }

  func entry(_ n: Int, name: String? = nil) throws -> URL {
    let dir = root.appendingPathComponent(name ?? String(format:"%064x",n)).appendingPathComponent(StemSet.bs.key)
    try fm.createDirectory(at:dir,withIntermediateDirectories:true)
    for part in StemSet.bs.model.parts {
      try Data(repeating:UInt8(n),count:16_384).write(to:dir.appendingPathComponent(part+".wav"))
    }
    let manifest = dir.appendingPathComponent("set.json")
    try JSONEncoder().encode(StemSet.bs).write(to:manifest)
    try fm.setAttributes([.modificationDate:Date(timeIntervalSince1970:Double(1000+n))],ofItemAtPath:manifest.path)
    return dir.resolvingSymlinksInPath()
  }

  @Test func evictsTenOldestWhileKeepingRecentPlayingAndSavedVersions() throws {
    defer { try? fm.removeItem(at:fixture.root) }
    let dirs = try (0..<15).map { try entry($0) }
    let saved = dirs[0].deletingLastPathComponent().lastPathComponent + "/" + StemSet.bs.key
    let pins = StemCache.Pins(sources:[dirs[1].deletingLastPathComponent().lastPathComponent],paths:[saved])
    let playing = try StemCache.Hold(dirs[2],touch:false)
    _ = try StemCache.Hold(dirs[3])
    let entries = try StemCache.inventory(root,pins:pins)
    #expect(entries.last.map { fingerprint($0.folder) } == fingerprint(dirs[3]))
    let bytes = entries.filter { dirs[4...13].map(fingerprint).contains(fingerprint($0.folder)) }.reduce(Int64(0)) { $0+$1.bytes }
    #expect(bytes > 0)
    let freed = try withExtendedLifetime(playing) {
      try StemCache.reclaim(root,minimum:1,target:bytes,pins:pins,planned:bytes)
    }
    #expect(freed == bytes)
    for (i,dir) in dirs.enumerated() {
      #expect(fm.fileExists(atPath:dir.path) == !(4...13).contains(i))
    }
  }

  @Test func skipsForeignFilesLinksPartialSetsAndImpossibleRequests() throws {
    defer { try? fm.removeItem(at:fixture.root) }
    let dirs = try (1...5).map { try entry($0) }
    let outside = fixture.root.appendingPathComponent("original.wav")
    try Data([1,2,3]).write(to:outside)
    try Data([1]).write(to:dirs[0].appendingPathComponent("personal.txt"))
    try fm.removeItem(at:dirs[1].appendingPathComponent("bass.wav"))
    let link = dirs[2].appendingPathComponent("drums.wav")
    try fm.removeItem(at:link)
    try fm.createSymbolicLink(at:link,withDestinationURL:outside)
    let aux = dirs[3].appendingPathComponent("Library/Caches/mlx-spectro")
    try fm.createDirectory(at:aux,withIntermediateDirectories:true)
    try Data([1]).write(to:aux.appendingPathComponent("spec_mlx_autotune.json"))
    let entries = try StemCache.inventory(root,pins:.init())
    #expect(entries.map { fingerprint($0.folder) } == dirs.suffix(2).map(fingerprint))
    #expect(try StemCache.reclaim(root,minimum:1_000_000_000,target:1_000_000_000,pins:.init()) == 0)
    #expect(dirs.allSatisfy { fm.fileExists(atPath:$0.path) })
    _ = try StemCache.reclaim(root,minimum:1,target:1,pins:.init())
    #expect(!fm.fileExists(atPath:dirs[3].path))
    #expect(try Data(contentsOf:outside) == Data([1,2,3]))
  }

  @Test func forecastUsesRealFramesOncePerMissingVersion() throws {
    defer { try? fm.removeItem(at:fixture.root) }
    let a = try fixture.tone("source",440)
    var batch = [(URL,StemSet)]()
    for n in 1...11 {
      let url = fixture.root.appendingPathComponent("track-\(n).caf")
      try fm.copyItem(at:a.url,to:url)
      batch.append((url,.bs))
    }
    _ = try entry(0,name:StemSet.directory(batch[0].0,root:root).lastPathComponent)
    batch.append(batch[1])
    let result = try StemBudget.forecast(batch,root:root)
    #expect(result.output == StemBudget.required(frames:22*48000,rate:48000,set:.bs)*10)
    #expect(result.scratch == 22*48000*8)
    #expect(StemAllowance.capacity >= 10)
  }

  @Test func reservesTheNextNineJobsBeforeTheFirstRender() throws {
    defer { try? fm.removeItem(at:fixture.root) }
    let a = try fixture.tone("batch",220)
    let urls = try (1...9).map { n in
      let url = fixture.root.appendingPathComponent("future-\(n).caf")
      try fm.copyItem(at:a.url,to:url)
      return url
    }
    let dirs = try (1...12).map { try entry($0) }
    let inventory = try StemCache.inventory(root,pins:.init())
    let firstTen = inventory.prefix(10).reduce(Int64(0)) { $0+$1.bytes }
    let one = StemBudget.required(frames:22*48_000,rate:48_000,set:.bs)
    let used = try StemBudget.used(root)
    let cap = used + 10*one - firstTen
    let pin = fingerprint(dirs[11])
    let batch = StemBudget.Batch(upcoming:urls.map { ($0,.bs) },protected:[],
                                 saved:{ StemCache.Pins(sources:[pin]) })
    #expect(used+one < cap && used+10*one > cap)
    try StemBudget.check(root,frames:22*48_000,rate:48_000,set:.bs,batch:batch,cap:cap)
    #expect(try StemBudget.used(root) + 10*one <= cap)
    #expect(dirs.prefix(10).allSatisfy { !fm.fileExists(atPath:$0.path) })
    #expect(dirs.suffix(2).allSatisfy { fm.fileExists(atPath:$0.path) })
  }

  @Test func oldAndNewRepertoireEntriesPinOnlyTheRelevantRecording() throws {
    defer { try? fm.removeItem(at:fixture.root) }
    let a = try fixture.tone("pinned",220)
    let version = try #require(RadioAnalysisCache.FileVersion(a.url))
    let digest = try StemSet.directory(a.url).lastPathComponent
    let index = fixture.root.appendingPathComponent("index.plist")
    let saved = fixture.root.appendingPathComponent("repertoire")
    try fm.createDirectory(at:saved,withIntermediateDirectories:true)
    let file = saved.appendingPathComponent("example.plist")
    var e = Repertoire.Entry(name:"test",notes:"",feedback:"",adapt:"",
      draft:.init(parts:[.init(deck:1,id:a.id,start:0,end:8,cue_seconds:0,stem:"drums",stem_set:StemSet.bs.key)]),
      cuts:[],files:[a.id:version],credits:[:])
    let encoder = PropertyListEncoder()
    try encoder.encode(e).write(to:file)
    try encoder.encode(["locators":[a.url.path:["audio":version]]]).write(to:index)
    var pins = StemCache.Pins()
    try Repertoire.collectPins(folder:saved,index:index,into:&pins)
    #expect(pins.paths == [digest+"/"+StemSet.bs.key] && pins.unresolved.isEmpty)
    try fm.removeItem(at:index)
    e.stemSources = [a.id:digest]
    try encoder.encode(e).write(to:file)
    var second = StemCache.Pins()
    try Repertoire.collectPins(folder:saved,index:index,into:&second)
    #expect(second.paths == pins.paths && second.unresolved.isEmpty)
  }

  @Test(.enabled(if:ProcessInfo.processInfo.environment["DJ_CHECK_STEM_INVENTORY"] == "1"))
  func inspectLocalInventoryWithoutEviction() throws {
    let pins = try Repertoire.stemPins()
    let candidates = try StemCache.inventory(StemSet.folder,pins:pins)
    let bytes = candidates.prefix(10).reduce(Int64(0)) { $0+$1.bytes }
    print("Read-only cache audit · pinned \(pins.paths.count) · unresolved \(pins.unresolved.count) · eligible \(candidates.count) · oldest ten \(bytes) bytes")
    #expect(candidates.allSatisfy { !pins.protects($0.folder) })
  }
}
