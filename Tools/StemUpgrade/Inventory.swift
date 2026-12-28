// SPDX-License-Identifier: MIT
import Foundation
import CryptoKit
import AVFoundation

typealias Object = [String:Any]
struct PlayerIssue: LocalizedError {
  var errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

struct Inventory: Sendable {
  struct Item: Sendable {
    let url: URL
    let fingerprint: String
    let bytes: Int64
    var existing: Set<String>
    func size(_ set: StemSet) -> Int64 { bytes * Int64(set.model.parts.count) / 4 }
    var title: String { url.deletingPathExtension().lastPathComponent }
  }
  var items: [Item] = []
  var missing: [String] = []
  var cachedBytes: Int64 = 0
  func pending(_ set: StemSet) -> [Item] { items.filter { !$0.existing.contains(set.key) } }
  static let version = "demucs-mlx-1.4.6-htdemucs-339d267a-safe-v2-four-stem"

  // The two Mac apps use different cache identifiers. Use exactly the original
  // file identity. A title match alone can select a different master or remix.
  static func fingerprints(_ url: URL) -> [String] {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath:url.path),
          let size = attrs[.size] as? NSNumber, let inode = attrs[.systemFileNumber] as? NSNumber,
          let time = attrs[.modificationDate] as? Date else { return [] }
    let path = url.standardizedFileURL
    let stamp = String(time.timeIntervalSince1970)
    let legacy = [path.resolvingSymlinksInPath().path,size.stringValue,stamp].joined(separator:"|")
    let standalone = [version,path.path,inode.stringValue,size.stringValue,stamp].joined(separator:"\n")
    return [legacy,standalone].map { data in
      SHA256.hash(data:Data(data.utf8)).map { String(format:"%02x",$0) }.joined()
    }
  }

  static func scan(cache: URL = FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0],
                   destination: URL = StemSet.folder) throws -> Inventory {
    let files = FileManager.default
    var old = [String:URL](), paths = Set<String>()
    func dirs(_ folder: URL) -> [URL] {
      (try? files.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)) ?? []
    }
    for app in ["4-4 radio","DJ Harness","four-four"] {
      let root = cache.appendingPathComponent(app)
      for backend in dirs(root.appendingPathComponent("Stems")) {
        if app != "DJ Harness" && ![version,"hpss-v5-four-stem"].contains(backend.lastPathComponent) { continue }
        for folder in dirs(backend) where folder.lastPathComponent.count == 64 {
          guard StemSet.fine.model.parts.allSatisfy({
            files.isReadableFile(atPath:folder.appendingPathComponent($0+".caf").path)
          }) else { continue }
          old[folder.lastPathComponent] = folder
        }
      }
      // Read the local library index only. No database keys or model access.
      for library in dirs(root.appendingPathComponent("Analysis-v1")) {
        let file = library.appendingPathComponent("measurements.plist")
        if let data = try? Data(contentsOf:file),
           let plist = try? PropertyListSerialization.propertyList(from:data,format:nil) as? Object,
           let locators = plist["locators"] as? Object {
          paths.formUnion(locators.keys.filter { $0.hasPrefix("/") })
        }
      }
    }
    var inventory = Inventory()
    var seen = Set<String>()
    for path in paths.sorted() {
      try Task.checkCancellation()
      let url = URL(fileURLWithPath:path,isDirectory:false)
      let ids = fingerprints(url).filter { old[$0] != nil }
      guard let id = ids.first, let folder = old[id] else { continue }
      var st = stat()
      // Never cause a cloud placeholder to download.
      guard lstat(path,&st) == 0, st.st_flags & UInt32(SF_DATALESS) == 0,
            (st.st_mode & S_IFMT) == S_IFREG else { continue }
      for key in ids { old[key] = nil }
      guard let identity = try? StemSet.directory(url,root:destination).lastPathComponent,
            seen.insert(identity).inserted else { continue }
      let size = (try? files.attributesOfItem(atPath:folder.appendingPathComponent("vocals.caf").path)[.size] as? NSNumber)?.int64Value ?? 0
      let existing = [StemSet.fine,StemSet.bs].filter { (try? StemSet.open($0.key,url,root:destination)) != nil }
      inventory.items.append(Item(url:url,fingerprint:id,bytes:size*4,existing:Set(existing.map(\.key))))
    }
    inventory.missing = Array(old.keys).sorted()
    inventory.cachedBytes = try StemBudget.used(destination)
    return inventory
  }
}
