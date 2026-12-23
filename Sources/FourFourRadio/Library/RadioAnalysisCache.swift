import Darwin
import Foundation

struct RadioAnalysisCache: Sendable {
  let directory: URL

  static func forLibrary(_ libraryID: String) -> Self {
    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    return Self(
      directory: caches.appendingPathComponent(
        RadioIdentity.folder + "/Analysis-v1/" + libraryID, isDirectory: true))
  }

  var indexFile: URL { directory.appendingPathComponent("measurements.plist", isDirectory: false) }
  func excerptFile(_ fingerprint: String) -> URL {
    directory.appendingPathComponent("Excerpts", isDirectory: true)
      .appendingPathComponent(fingerprint + ".plist", isDirectory: false)
  }

  // Atomic replacement changes the inode. In-place edits change the change time,
  // even when an editor restores the original modification time.
  struct FileVersion: Codable, Equatable {
    let device: Int32, inode: UInt64, size: Int64
    let modified: Int, modifiedNanos: Int, changed: Int, changedNanos: Int

    init?(_ url: URL, followLinks: Bool = true) {
      var info = stat()
      let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
        guard let path else { return -1 }
        return fstatat(AT_FDCWD, path, &info, followLinks ? 0 : AT_SYMLINK_NOFOLLOW)
      }
      guard result == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      modified = info.st_mtimespec.tv_sec
      modifiedNanos = info.st_mtimespec.tv_nsec
      changed = info.st_ctimespec.tv_sec
      changedNanos = info.st_ctimespec.tv_nsec
    }

    // A volume can get a different device number after a restart. Use only
    // when the caller has already matched the recording's path.
    func matchesAtSamePath(_ other: Self) -> Bool {
      inode == other.inode && size == other.size &&
        modified == other.modified && modifiedNanos == other.modifiedNanos &&
        changed == other.changed && changedNanos == other.changedNanos
    }
  }

  static func read<T: Decodable>(_ type: T.Type, from url: URL, maxBytes: Int) -> T? {
    guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? file.close() }
    guard let data = try? file.read(upToCount: maxBytes + 1), data.count <= maxBytes else {
      return nil
    }
    return try? PropertyListDecoder().decode(type, from: data)
  }

  static func write<T: Encodable>(_ value: T, to url: URL) {
    // A missing or unwritable cache must never prevent a search or audio inspection.
    guard let data = try? PropertyListEncoder().encode(value) else { return }
    try? FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: url, options: .atomic)
  }
}
