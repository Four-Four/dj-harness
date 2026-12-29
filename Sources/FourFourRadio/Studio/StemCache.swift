// SPDX-License-Identifier: MIT
import Foundation

/// Only the writer removes cache entries. Readers take a shared lock on the
/// manifest while preparing a score and retain it for the score's lifetime.
/// Browsing the catalogue and checking status must not refresh recency.
enum StemCache {
  final class Hold: Sendable {
    private let fd: Int32
    init(_ folder: URL, touch: Bool = true) throws {
      let path = folder.appendingPathComponent("set.json").path
      let file = open(path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK)
      var info = stat(), current = stat()
      guard file >= 0, flock(file,LOCK_SH|LOCK_NB) == 0, fstat(file,&info) == 0,
            (info.st_mode & S_IFMT) == S_IFREG, lstat(path,&current) == 0,
            current.st_ino == info.st_ino, current.st_dev == info.st_dev else {
        if file >= 0 { close(file) }
        throw PlayerIssue("This separation is unavailable. Request it again.")
      }
      fd = file
      if touch { _ = futimes(file,nil) }
    }
    deinit { close(fd) }
  }

  struct Pins {
    var sources = Set<String>()
    var paths = Set<String>()
    var unresolved = Set<String>()
    func protects(_ folder: URL) -> Bool {
      sources.contains(folder.deletingLastPathComponent().lastPathComponent) ||
      unresolved.contains(folder.lastPathComponent) ||
        paths.contains(folder.deletingLastPathComponent().lastPathComponent + "/" + folder.lastPathComponent)
    }
  }

  struct Victim {
    let folder: URL
    let age: Date
    let bytes: Int64
    let inode: UInt64
  }

  // Never recurse into unknown contents. Jobs, user files, links, incomplete
  // sets, model weights, originals and unrelated directories are ineligible.
  private static func entry(_ folder: URL) -> Victim? {
    let fm = FileManager.default
    let manifest = folder.appendingPathComponent("set.json")
    var info = stat()
    guard lstat(folder.path,&info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
          lstat(manifest.path,&info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
          info.st_size <= 4096, info.st_nlink == 1,
          let data = try? Data(contentsOf:manifest),
          let spec = try? JSONDecoder().decode(StemSet.self,from:data), spec.key == folder.lastPathComponent,
          let contents = try? fm.contentsOfDirectory(atPath:folder.path) else { return nil }
    let names = Set(spec.model.parts.map { $0+".wav" } + ["set.json"])
    guard Set(contents).subtracting(["Library"]) == names else { return nil }
    var files = Array(names)
    // Some MLX workers create this local tuning file inside the job.
    if contents.contains("Library") {
      var dir = folder.appendingPathComponent("Library")
      for name in ["Caches","mlx-spectro","spec_mlx_autotune.json"] {
        var d = stat()
        guard lstat(dir.path,&d) == 0, (d.st_mode & S_IFMT) == S_IFDIR,
              (try? fm.contentsOfDirectory(atPath:dir.path)) == [name] else { return nil }
        dir = dir.appendingPathComponent(name)
      }
      files.append("Library/Caches/mlx-spectro/spec_mlx_autotune.json")
    }
    var bytes: Int64 = 0
    for name in files {
      var file = stat()
      guard lstat(folder.appendingPathComponent(name).path,&file) == 0,
            (file.st_mode & S_IFMT) == S_IFREG, file.st_nlink == 1, file.st_size > 0 else { return nil }
      bytes += file.st_blocks * 512
    }
    let stamp = info.st_mtimespec
    return Victim(folder:folder,age:Date(timeIntervalSince1970:Double(stamp.tv_sec)+Double(stamp.tv_nsec)/1e9),
                  bytes:bytes,inode:info.st_ino)
  }

  static func inventory(_ root: URL, pins: Pins) throws -> [Victim] {
    let fm = FileManager.default
    var victims = [Victim]()
    for source in try fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil,options:.skipsHiddenFiles) {
      try Task.checkCancellation()
      var info = stat()
      guard source.lastPathComponent.range(of:"^[0-9a-f]{64}$",options:.regularExpression) != nil,
            lstat(source.path,&info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { continue }
      for folder in try fm.contentsOfDirectory(at:source,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)
          where !pins.protects(folder) {
        if let candidate = entry(folder) { victims.append(candidate) }
      }
    }
    return victims.sorted { $0.age == $1.age ? $0.folder.path < $1.folder.path : $0.age < $1.age }
  }

  /// Caller holds .processing. Select enough complete sets before removing
  /// anything. A concurrent reader wins, even if it opened after the scan.
  static func reclaim(_ root: URL, minimum: Int64, target: Int64, pins: Pins, planned: Int64 = 0) throws -> Int64 {
    guard target > 0 else { return 0 }
    var locked = [(Victim,Int32)](), bytes: Int64 = 0
    defer { for (_,fd) in locked { close(fd) } }
    for item in try inventory(root,pins:pins) {
      try Task.checkCancellation()
      let fd = open(item.folder.appendingPathComponent("set.json").path,O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK)
      guard fd >= 0 else { continue }
      guard flock(fd,LOCK_EX|LOCK_NB) == 0, let current = entry(item.folder),
            current.inode == item.inode, current.age == item.age else { close(fd); continue }
      locked.append((current,fd))
      bytes += current.bytes
      if bytes >= target { break }
    }
    guard bytes >= minimum else { return 0 }
    // Reserve extra room only when possible. Never flush the entire cache
    // for a speculative target which cannot fit.
    if bytes < target {
      let goal = bytes >= planned ? max(planned,minimum) : minimum
      while let last = locked.last, bytes-last.0.bytes >= goal {
        bytes -= last.0.bytes
        close(locked.removeLast().1)
      }
    }
    try Task.checkCancellation()
    for (item,_) in locked { try FileManager.default.removeItem(at:item.folder) }
    return bytes
  }
}

extension StemSet.Cached {
  func hold(touch: Bool = true) throws -> StemCache.Hold {
    guard let file = files.values.first else { throw PlayerIssue("Missing separation files.") }
    return try StemCache.Hold(file.deletingLastPathComponent(),touch:touch)
  }
}
