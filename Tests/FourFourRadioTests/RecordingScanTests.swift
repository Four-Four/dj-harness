import AVFoundation
import Testing
@testable import FourFourRadio

struct RecordingScanTests {
  let f = PassageTests()

  @Test func leadChangesAreIndependentOfLayerOrSampleOrder() {
    var show = PerformanceLog.Show(file:"fixture.wav")
    show.points = [PerformanceMoment(0,["a","b"],nil,"score",lead:"a"),
                   PerformanceMoment(2,["a","b"],nil,"score",lead:"b"),
                   PerformanceMoment(3,["b","c"],nil,"score",lead:"b"),
                   PerformanceMoment(4,["b"],nil,nil),PerformanceMoment(6,["b","c"],nil,nil),
                   PerformanceMoment(10,["c"],nil,nil)]
    #expect(show.trackChanges.count == 6)
    #expect(show.handovers.map(\.time) == [2,10])
    #expect(show.handovers.map(\.inferred) == [false,true])
  }

  @Test(arguments:[44100.0,48000.0])
  func stereoBassChangeAndQuietGapSurviveCacheButProtectedAudioIsSkipped(rate:Double) throws {
    defer { try? FileManager.default.removeItem(at:f.root) }
    try FileManager.default.createDirectory(at:f.root,withIntermediateDirectories:true)
    let url = f.root.appendingPathComponent("level.wav")
    let db = f.root.appendingPathComponent("memory.sqlite")
    let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate:rate,channels:2))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:UInt32(rate/2)))
    pcm.frameLength = pcm.frameCapacity
    let p = try #require(pcm.floatChannelData)
    do {
      let wav = try AVAudioFile(forWriting:url,settings:fmt.settings)
      for half in 0..<40 {
        let frequency = half < 10 ? 60.0 : 1200.0
        for i in 0..<Int(pcm.frameLength) {
          p[0][i] = half == 28 ? 0 : Float(0.3*sin(Double(i)*2*Double.pi*frequency/rate))
          p[1][i] = -p[0][i]
        }
        try wav.write(from:pcm)
      }
    }
    var show = PerformanceLog.Show(file:"level.wav")
    show.version = RadioAnalysisCache.FileVersion(url,followLinks:false)
    show.frames = 20*48000
    show.points = [PerformanceMoment(0,["a"],nil,nil)]
    let index = db.appendingPathExtension("performances").appendingPathComponent(show.id.uuidString+".plist")
    RadioAnalysisCache.write(show,to:index)
    let cache = PerformanceLog.IndexCache()
    let initial = try #require(PerformanceLog.load(show.id,library:db,cache:cache))
    #expect(initial.protected.isEmpty)
    let scan = try RecordingScan.run(show,library:db,root:f.root)
    #expect(scan.envelope.count == 40)
    let first = try #require(scan.changes.first)
    print("Scan at \(rate) Hz, changes \(scan.changes)")
    #expect(first.time == 5)
    #expect(abs(first.level) < 0.02)
    #expect(first.bass < -20)
    #expect(scan.changes.contains { $0.time == 14 && $0.quiet })
    let cached = try #require(RecordingScan.cached(show,library:db,root:f.root))
    #expect(cached.envelope == scan.envelope)
    show.protected = [4*48000..<6*48000]
    RadioAnalysisCache.write(show,to:index)
    #expect(RecordingScan.cached(show,library:db,root:f.root) == nil)
    #expect(PerformanceLog.load(show.id,library:db,cache:cache)?.protected == show.protected)
    #expect(throws:PlayerIssue.self) {
      try PerformanceLog.read(show.id.uuidString,library:db,start:4,seconds:1,root:f.root,cache:cache)
    }
    let restricted = try RecordingScan.run(show,library:db,root:f.root)
    #expect(restricted.envelope[10] == 0 && restricted.changes.allSatisfy { $0.time > 10 })
    try Data(count:512).write(to:url,options:.atomic)
    #expect(RecordingScan.cached(show,library:db,root:f.root) == nil)
    #expect(throws:PlayerIssue.self) { try RecordingScan.run(show,library:db,root:f.root) }
  }
}
