// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import CryptoKit
import Foundation

/// The DJ supplies an existing library ID. The Mac selects the source URL,
/// interpreter, worker and cache. No paths or shell commands come from the DJ.
package enum StemSeparationService {
  package static var radioUsesDemucs: Bool { DemucsStemSeparator.Runtime.installed != nil }

  package static func validInstallation(_ folder: URL) -> Bool {
    DemucsStemSeparator.Runtime.check(folder)
  }

  private static var root: URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("DJ Harness/Stems", isDirectory: true)
  }

  static func folder(for url: URL, in directory: URL) -> URL? {
    guard url.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
          let size = attributes[.size] as? NSNumber, let modified = attributes[.modificationDate] as? Date,
          let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
    let identity = [DemucsStemSeparator.cacheVersion, url.standardizedFileURL.path,
                    inode.stringValue, size.stringValue, String(modified.timeIntervalSince1970)].joined(separator: "\n")
    let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent(key, isDirectory: true)
  }

  static func parts(in folder: URL, extension suffix: String) -> [String: URL] {
    let files = FileManager.default
    guard files.fileExists(atPath: folder.path) else { return [:] }
    var result = [String: URL]()
    for part in StemKind.allCases {
      let file = folder.appendingPathComponent(part.rawValue + "." + suffix)
      if files.isReadableFile(atPath: file.path) { result[part.rawValue] = file }
    }
    return result
  }

  package static func radioStems(for url: URL) -> [String: URL] {
    let sidecars = parts(in: url.deletingPathExtension().appendingPathExtension("stems"), extension: "wav")
    if !sidecars.isEmpty { return sidecars }
    guard let cache = folder(for: url, in: root) else { return [:] }
    let stems = parts(in: cache, extension: "caf")
    return stems.count == 4 ? stems : [:]
  }

  /// Called from the asynchronous stem queue, never on the audio thread.
  /// Only publish a complete directory after validating the source and every stem.
  package static func prepareRadio(_ url: URL, testDirectory: URL? = nil) async throws -> [String: URL] {
    let directory = testDirectory ?? root
    guard let cache = folder(for: url, in: directory) else { throw DemucsStemSeparator.Failure.unsupportedSource }
    let existing = parts(in: cache, extension: "caf")
    if existing.count == 4 { return existing }
    let files = FileManager.default
    let staging = directory.appendingPathComponent("job-" + UUID().uuidString, isDirectory: true)
    try files.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: staging) }
    try DemucsStemSeparator.separate(sourceURL: url, outputDirectory: staging)
    try Task.checkCancellation()
    guard folder(for: url, in: directory) == cache else { throw DemucsStemSeparator.Failure.unsupportedSource }
    if files.fileExists(atPath: cache.path) {
      let ready = parts(in: cache, extension: "caf")
      if ready.count == 4 { return ready }
      _ = try files.replaceItemAt(cache, withItemAt: staging)
    } else {
      try files.moveItem(at: staging, to: cache)
    }
    let result = parts(in: cache, extension: "caf")
    guard result.count == 4 else { throw DemucsStemSeparator.Failure.invalidOutput }
    return result
  }
}
