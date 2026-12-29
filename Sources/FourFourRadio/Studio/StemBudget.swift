// SPDX-License-Identifier: MIT
import Foundation

/// The batch upgrader and the player share a writer lease. A second request
/// checks the cache again after acquiring it. Readers hold individual manifests, never the writer lease.
enum StemBudget {
  static let choices = [256, 320, 384, 512, 768, 1024]
  static let defaultGB = 256
  static let gigabyte: Int64 = 1_000_000_000
  static var setting: URL { StemWorker.root.appendingPathComponent("cache-limit-gb") }
  static func selectedGB(at url: URL = setting) -> Int {
    guard let raw = try? String(contentsOf:url,encoding:.utf8), let n = Int(raw), choices.contains(n) else {
      return defaultGB
    }
    return n
  }
  static func setGB(_ count: Int, at url: URL = setting) throws {
    guard choices.contains(count) else { throw PlayerIssue("Invalid cache size.") }
    try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
    try String(count).write(to:url,atomically:true,encoding:.utf8)
  }
  static var limit: Int64 { Int64(selectedGB())*gigabyte }

  enum Capacity: LocalizedError {
    case disk
    case cache(required: Int64, available: Int64, limit: Int64)
    var errorDescription: String? {
      switch self {
      case .disk: "Insufficient free space for separation. Keep at least 2 GB free after processing."
      case .cache(let needed,let available,let limit):
        "Stem cache limit \(limit/StemBudget.gigabyte) GB. Need \((needed+999_999)/1_000_000) MB, \(available/1_000_000) MB available. Use cached stems or a shorter excerpt."
      }
    }
  }

  static func required(frames: Int64, rate: Double, set: StemSet) -> Int64 {
    let window = min(frames,Int64(ceil(((set.seconds ?? Double(frames)/rate)+4)*rate)))
    return (window*8+65_536)*Int64(set.model.parts.count)
  }

  static func validate(required: Int64, used: Int64, limit: Int64) throws {
    let available = max(0,limit-used)
    guard required <= available else { throw Capacity.cache(required:required,available:available,limit:limit) }
  }

  static func acquire(_ root: URL) async throws -> Int32 {
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    let fd = open(root.appendingPathComponent(".processing").path,O_CREAT|O_RDWR|O_NOFOLLOW|O_CLOEXEC,0o600)
    guard fd >= 0 else { throw PlayerIssue("Cannot open the stem cache.") }
    do {
      while flock(fd,LOCK_EX|LOCK_NB) != 0 {
        guard errno == EWOULDBLOCK || errno == EINTR else { throw PlayerIssue("Stem cache is unavailable.") }
        try await Task.sleep(for:.milliseconds(150))
      }
      return fd
    } catch { close(fd); throw error }
  }

  static func used(_ root: URL) throws -> Int64 {
    if !FileManager.default.fileExists(atPath:root.path) { return 0 }
    let keys: Set<URLResourceKey> = [.isRegularFileKey,.fileAllocatedSizeKey,.fileSizeKey]
    var failure: Error?
    guard let iter = FileManager.default.enumerator(at:root,includingPropertiesForKeys:Array(keys),
      options:.skipsHiddenFiles,errorHandler:{ _,error in failure = error; return false }) else {
      throw PlayerIssue("Cannot read stem cache size.")
    }
    var total: Int64 = 0
    for case let url as URL in iter {
      try Task.checkCancellation()
      let values = try url.resourceValues(forKeys:keys)
      if values.isRegularFile == true {
        total += Int64(values.fileAllocatedSize ?? values.fileSize ?? 0)
      }
    }
    if let failure { throw failure }
    return total
  }

  struct Batch: Sendable {
    var upcoming: [(URL,StemSet)]
    var protected: [URL]
    var saved: @Sendable () throws -> StemCache.Pins
  }

  /// Future jobs run in sequence. Reserve the sum of their outputs but
  /// only the largest scratch buffer. Count neither hits nor duplicates.
  static func forecast(_ jobs: [(URL,StemSet)], root: URL) throws -> (output:Int64,scratch:Int64) {
    var output: Int64 = 0, scratch: Int64 = 0
    var seen = Set<String>()
    for (url,spec) in jobs {
      try Task.checkCancellation()
      guard let digest = try? StemSet.directory(url,root:root).lastPathComponent,
            seen.insert(digest + "/" + spec.key).inserted,
            (try? StemSet.open(spec.key,url,root:root)) == nil,
            let reader = try? PCMReader(url) else { continue }
      let frames = reader.length, hz = reader.processingFormat.sampleRate
      guard frames > 0, frames <= 90_000_000, hz > 0, hz <= 96000, Double(frames) <= 1800*hz,
            (spec.start ?? 0) + (spec.seconds ?? 0) <= Double(frames)/hz else { continue }
      output += required(frames:frames,rate:hz,set:spec)
      scratch = max(scratch,min(frames,Int64(ceil(((spec.seconds ?? Double(frames)/hz)+4)*hz)))*8)
    }
    return (output,scratch)
  }

  static func check(_ root: URL, frames: Int64, rate: Double, set: StemSet, batch: Batch? = nil,
                    cap: Int64 = limit) throws {
    let window = min(frames,Int64(ceil(((set.seconds ?? Double(frames)/rate)+4)*rate)))
    let output = required(frames:frames,rate:rate,set:set)
    try validate(required:output,used:0,limit:cap)
    var total = try used(root)
    func diskFree() throws -> Int64 {
      guard let free = try root.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
        else { throw Capacity.disk }
      return Int64(free)
    }
    let free = try diskFree()
    let safety: Int64 = 2_000_000_001
    if let batch {
      let future = try forecast(batch.upcoming,root:root)
      // Keep an extra GB of working room. On pressure, prioritise the
      // requested batch, then the current job, over that extra reserve.
      let reserve = min(cap,output + future.output + gigabyte)
      let disk = safety + max(window*8,future.scratch)
      let target = max(total + reserve - cap, reserve + disk - free)
      if target > 0 {
        var pins = try batch.saved()
        for url in batch.protected {
          if let source = try? StemSet.directory(url,root:root) { pins.sources.insert(source.lastPathComponent) }
        }
        let minimum = max(0,total + output - cap, output + window*8 + safety - free)
        let planned = max(minimum,total + output + future.output - cap,output + future.output + disk - free)
        if try StemCache.reclaim(root,minimum:minimum,target:target,pins:pins,planned:planned) > 0 {
          total = try used(root)
        }
      }
    }
    try validate(required:output,used:total,limit:cap)
    guard try diskFree() >= output + window*8 + safety else { throw Capacity.disk }
  }
}
