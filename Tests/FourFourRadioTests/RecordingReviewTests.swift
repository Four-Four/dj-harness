import AppKit
import SwiftUI
import Testing
@testable import FourFourRadio

struct RecordingReviewTests {
  @Test @MainActor func recordingWindowHandlesCompactAndRegularWidths() async throws {
    _ = NSApplication.shared
    let domain = "review-window-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:domain))
    defaults.set(true,forKey:"folderMode")
    let f = PassageTests()
    defer {
      defaults.removePersistentDomain(forName:domain)
      try? FileManager.default.removeItem(at:f.root)
    }
    let sample = try f.tone("one",220)
    let db = f.root.appendingPathComponent("fixture.sqlite")
    var index = PerformanceLog.Show(file:"Unavailable.wav")
    index.frames = 96000
    index.points = [PerformanceMoment(0,["one"],nil,nil),PerformanceMoment(1,["two","one"],nil,"Mix")]
    RadioAnalysisCache.write(index,to:db.appendingPathExtension("performances").appendingPathComponent(index.id.uuidString+".plist"))
    let station = Station(defaults:defaults,output:RouteFixture([RouteFixture.local]).output())
    station.catalog = Catalog([sample],memoryURL:db)
    let host = NSHostingController(rootView:RecordingsBrowser(station:station))
    host.sizingOptions = []
    let window = NSWindow(contentViewController:host)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    for size in [NSSize(width:720,height:420),NSSize(width:900,height:590)] {
      window.setContentSize(size)
      try await Task.sleep(for:.milliseconds(150))
      host.view.layoutSubtreeIfNeeded()
      #expect(host.view.bounds.width == size.width && host.view.bounds.height == size.height)
      let bitmap = try #require(host.view.bitmapImageRepForCachingDisplay(in:host.view.bounds))
      host.view.cacheDisplay(in:host.view.bounds,to:bitmap)
      #expect(bitmap.pixelsWide >= Int(size.width))
    }
    #expect(station.lines.isEmpty && !station.working && !station.audio.playing)
  }

  // Optional read-only probe of finished WAVs. Write summaries in a temporary
  // copy of the performance index. Never change the user's original index.
  @Test(.enabled(if:ProcessInfo.processInfo.environment["DJ_CHECK_PERFORMANCES"] != nil))
  func existingRecordingFiles() throws {
    let env = ProcessInfo.processInfo.environment
    let original = URL(fileURLWithPath:try #require(env["DJ_CHECK_PERFORMANCES"]))
    let root = URL(fileURLWithPath:try #require(env["DJ_CHECK_WAV_FOLDER"]))
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let db = tmp.appendingPathComponent("review.sqlite")
    try FileManager.default.createDirectory(at:tmp,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:tmp) }
    try FileManager.default.copyItem(at:original,to:db.appendingPathExtension("performances"))
    let entries = PerformanceLog.entries(db,root:root)
    let available = entries.filter(\.available)
    if let longest = available.max(by:{ $0.seconds < $1.seconds }) {
      let show = try #require(PerformanceLog.load(longest.id,library:db))
      let start = Date()
      let scan = try RecordingScan.run(show,library:db,root:root)
      let measured = Date()
      let copy = try #require(RecordingScan.cached(show,library:db,root:root))
      print("Level scan · \(Int(show.seconds))s · \(show.handovers.count) lead changes · \(scan.changes.count) checks · scan \(measured.timeIntervalSince(start))s · cache \(Date().timeIntervalSince(measured))s")
      #expect(copy.envelope == scan.envelope && !scan.envelope.isEmpty)
    }
    var recovered = 0, checked = 0, samples = 0
    for entry in available where entry.seconds > 5 {
      let show = try #require(PerformanceLog.load(entry.id,library:db))
      let file = try #require(PerformanceLog.locate(show,root:root))
      if file.lastPathComponent != show.file { recovered += 1 }
      let point = show.trackChanges.first { $0.ids.count > 1 && $0.time + 4 < entry.seconds }?.time ?? 0
      let lo = Int((point*48000).rounded())
      guard !show.protected.contains(where:{ $0.overlaps(max(0,lo-960)..<lo+192960) }) else { continue }
      let clip = try PerformanceLog.read(entry.id.uuidString,library:db,start:point,seconds:4,root:root)
      #expect(clip.pcm.frameLength == 192000 && !clip.moments.isEmpty)
      let reading = try #require(MixReading.measure(clip,bpm:120))
      #expect(reading.level.isFinite && reading.bass.isFinite)
      samples += Int(clip.pcm.frameLength)
      checked += 1
    }
    print("Timelines \(entries.count) · verified files \(available.count) · renamed \(recovered) · measured \(checked) windows, \(samples) frames")
    #expect(!entries.isEmpty && checked > 0)
  }

  @Test func reviewIsScopedAndCannotDirectPlayback() async throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    let song = try f.tone("a",330)
    let url = f.root.appendingPathComponent("memory.sqlite")
    let library = Catalog([song],memoryURL:url)
    var show = PerformanceLog.Show(file:"secret.wav")
    show.frames = 48000
    show.points = [PerformanceMoment(0,["a"],nil,nil)]
    let turn = DJTurn(messages:[],playing:false,recordingReview:RecordingReview(show,focus:0,catalog:library))
    var director = Director(provider:.openAI,model:"test",key:"test",web:true)
    var step = 0
    director.transport = { request in
      let body = try #require(try JSONSerialization.jsonObject(with:request.httpBody!) as? Object)
      let tools = try #require(body["tools"] as? [Object])
      #expect(tools.contains { $0["name"] as? String == "review_performance" })
      #expect(tools.allSatisfy { RecordingReview.tools.union(["reply"]).contains($0["name"] as? String ?? "") })
      let text = try Director.json(body)
      #expect(!text.contains("secret.wav") && text.contains(show.id.uuidString))
      var calls = [Object]()
      func add(_ tool:String,_ args:Object) throws {
        calls.append(["type":"function_call","call_id":UUID().uuidString,"name":tool,"arguments":try Director.json(args)])
      }
      step += 1
      if step == 1 {
        try add("choose_tracks",["ids":["a"]])
        try add("review_performance",["recording":UUID().uuidString])
        try add("save_note",["key":"mix","text":"The hats enter late","track_ids":["a"],"tags":["play-next"]])
      } else {
        #expect(text.contains("Only recorded set review") && text.contains("Review only the selected"))
        try add("reply",["message":"Check the hats.","transport":"resume"])
      }
      let result = try JSONSerialization.data(withJSONObject:["output":calls])
      return (result,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let answer = try await director.select(catalog:library,instructions:["Review"],notes:"",history:[],
      current:nil,excluded:[],mixPoints:true,dj:turn)
    #expect(answer.ids.isEmpty && answer.transport == nil && answer.replyOnly)
    let saved = try MusicMemory(url).recall(query:"hats",tracks:["a"],offset:0,limit:3)
    #expect(saved.first?.tags == ["recording-review"] && saved.first?.isListeningPriority == true)
  }
}
