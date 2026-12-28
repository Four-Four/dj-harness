// SPDX-License-Identifier: MIT
import Foundation

/// The batch upgrader and the player share a writer lease. A second request
/// checks the cache again after acquiring it. Readers never take the lease.
enum StemBudget {
  static let limit: Int64 = 256_000_000_000
  enum Capacity: LocalizedError {
    case disk, cache
    var errorDescription: String? {
      switch self {
      case .disk: "Insufficient free space for separation."
      case .cache: "The 256 GB stem cache is full."
      }
    }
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

  static func check(_ root: URL, frames: Int64, rate: Double, set: StemSet) throws {
    let window = min(frames,Int64(ceil(((set.seconds ?? Double(frames)/rate)+4)*rate)))
    let output = (window*8+65_536)*Int64(set.model.parts.count)
    let free = try root.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
    guard let free, Int64(free) > output + window*8 + 2_000_000_000 else {
      throw Capacity.disk
    }
    if try used(root) + output > limit {
      throw Capacity.cache
    }
  }
}
