// SPDX-License-Identifier: MIT
import Foundation
import Testing
@testable import FourFourRadio

struct WorkerSafetyTests {
  @Test func separationTimePersistsAndExpires() throws {
    let name = UUID().uuidString
    let store = try #require(UserDefaults(suiteName:name))
    defer { store.removePersistentDomain(forName:name) }
    let clock = StemAllowance(store), now = Date()
    #expect(clock.remaining(now) == 900)
    #expect(clock.begin(now))
    #expect(!clock.begin(now))
    #expect(clock.remaining(now+30) == 870)
    clock.finish(now+45)
    let next = StemAllowance(store)
    #expect(next.remaining(now+46) == 855)
    store.set(5,forKey:StemAllowance.key)
    #expect(next.remaining(now+47) == 255)
    #expect(next.remaining(now+3645) == 300)
    store.set(0,forKey:StemAllowance.key)
    #expect(!next.begin(now+3646))
  }

  @Test func queueCountsRunningJobAndAlwaysAllowsCacheHits() async throws {
    let name = UUID().uuidString
    let store = try #require(UserDefaults(suiteName:name))
    defer { store.removePersistentDomain(forName:name) }
    let queue = RadioStems(lookup:{ url in
      url.lastPathComponent == "cached.wav" ? ["vocals":url] : [:]
    },preferred:nil,allowance:StemAllowance(store),render:{ _ in
      try await Task.sleep(for:.seconds(20))
      return [:]
    },report:{ _ in })
    func song(_ id: String) -> Song {
      Song(id:id,title:id,url:URL(fileURLWithPath:"/tmp/"+name+"/"+id))
    }
    for i in 0..<StemAllowance.capacity {
      let reply = await queue.request(song(String(i)),checkOnly:false)
      #expect(reply.hasPrefix("Queued"))
    }
    let duplicate = await queue.request(song("3"),checkOnly:false)
    #expect(duplicate.hasPrefix("Queued · position"))
    let full = await queue.request(song("extra"),checkOnly:false)
    #expect(full.contains("queue full"))
    store.set(0,forKey:StemAllowance.key)
    let disabled = await queue.request(song("extra"),checkOnly:false)
    #expect(disabled.contains("allowance exhausted"))
    let hit = await queue.request(song("cached.wav"),checkOnly:false)
    #expect(hit.hasPrefix("Ready"))
    await queue.cancelAll()
  }

  @Test func loweringAllowanceCancelsAnActiveJob() async throws {
    let name = UUID().uuidString
    let store = try #require(UserDefaults(suiteName:name))
    defer { store.removePersistentDomain(forName:name) }
    let clock = StemAllowance(store)
    let job = Task {
      try await clock.run {
        try await Task.sleep(for:.seconds(6))
        return true
      }
    }
    let deadline = ContinuousClock.now + .seconds(2)
    while clock.remaining() == 900, ContinuousClock.now < deadline {
      try await Task.sleep(for:.milliseconds(10))
    }
    store.set(0,forKey:StemAllowance.key)
    await #expect(throws:StemAllowance.Exhausted.self) { try await job.value }
    store.set(15,forKey:StemAllowance.key)
    #expect(clock.remaining() <= 899)
    #expect(clock.begin())
    clock.finish()
  }

  @Test func cachedStemsRejectSymbolicLinks() throws {
    let (root,_,song) = try fixture("fixture")
    defer { try? FileManager.default.removeItem(at:root) }
    let base = try StemSet.directory(song,root:root)
    let set = StemSet.bs, folder = base.appendingPathComponent(set.key)
    let fm = FileManager.default
    try fm.createDirectory(at:folder,withIntermediateDirectories:true)
    try JSONEncoder().encode(set).write(to:folder.appendingPathComponent("set.json"))
    for name in set.model.parts {
      try fm.createSymbolicLink(at:folder.appendingPathComponent(name+".wav"),withDestinationURL:song)
    }
    #expect(throws:PlayerIssue.self) { try StemSet.open(set.key,song,root:root) }
  }

  private func fixture(_ script: String) throws -> (URL,URL,URL) {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("isolation " + UUID().uuidString)
    let job = base.appendingPathComponent("job")
    try fm.createDirectory(at:job,withIntermediateDirectories:true)
    try "private".write(to:base.appendingPathComponent("outside"),atomically:true,encoding:.utf8)
    let worker = base.appendingPathComponent("test.py")
    try script.write(to:worker,atomically:true,encoding:.utf8)
    return (base,job,worker)
  }

  @Test(.enabled(if:ProcessInfo.processInfo.environment["DJ_ISOLATION_TESTS"] == "1"))
  func restrictedWorkerCanOnlyWriteJobAndCannotUseNetwork() async throws {
    let (base,job,worker) = try fixture("""
      from pathlib import Path
      import socket
      def denied(operation):
          try:
              operation()
          except PermissionError:
              return
          raise RuntimeError("expected sandbox denial")
      denied(lambda: Path("../outside").read_text())
      denied(lambda: Path("../new").write_text("no"))
      denied(lambda: socket.socket().bind(("127.0.0.1",0)))
      Path("result").write_text("ok")
      """)
    defer { try? FileManager.default.removeItem(at:base) }
    try await StemWorker.execute(job,worker:worker,model:.bs,timeout:.seconds(5))
    #expect(try String(contentsOf:job.appendingPathComponent("result"),encoding:.utf8) == "ok")
  }

  @Test(.enabled(if:ProcessInfo.processInfo.environment["DJ_ISOLATION_TESTS"] == "1"), arguments:[false,true])
  func unresponsiveWorkerStops(cancel: Bool) async throws {
    let (base,job,worker) = try fixture("""
      import signal,time,os
      signal.signal(signal.SIGTERM,signal.SIG_IGN)
      with open('ready','w') as f:
          f.write(str(os.getpid()))
      time.sleep(12)
      """)
    defer { try? FileManager.default.removeItem(at:base) }
    let start = ContinuousClock.now
    let work = Task {
      try await StemWorker.execute(job,worker:worker,model:.bs,timeout:.seconds(cancel ? 10 : 2),grace:.milliseconds(150))
    }
    let marker = job.appendingPathComponent("ready")
    if cancel {
      while !FileManager.default.fileExists(atPath:marker.path), start.duration(to:.now) < .seconds(3) {
        try await Task.sleep(for:.milliseconds(30))
      }
      work.cancel()
    }
    do { try await work.value; Issue.record("Unresponsive worker succeeded") }
    catch is CancellationError { #expect(cancel) }
    catch { #expect(!cancel && error.localizedDescription.contains("timed out")) }
    #expect(start.duration(to:.now) < .seconds(5))
    let pid = try #require(Int32(String(contentsOf:marker,encoding:.utf8)))
    #expect(kill(pid,0) == -1 && errno == ESRCH)
  }
}
