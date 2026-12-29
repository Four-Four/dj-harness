// SPDX-License-Identifier: MIT
import Foundation

extension Repertoire.Entry {
  /// A model key alone is identical across recordings. Keep the recording
  /// fingerprint too, so saving one vocal does not pin the entire library.
  var stemReferences: [(String,String)] {
    var refs = cuts.map { ($0.id,$0.stem_set) }
    let parts = draft?.parts ?? []
    for part in parts {
      refs.append((part.id,part.stem_set))
      if let answer = part.answer, let call = parts.first(where:{
        $0.deck == answer.source && $0.start <= part.start && $0.end >= part.end
      }) { refs.append((call.id,answer.stem_set)) }
    }
    return refs.compactMap { id,key in
      guard let key, key != "original" else { return nil }
      return (id,key)
    }
  }
}

extension Repertoire {
  private struct Index: Decodable {
    struct Locator: Decodable { let audio: RadioAnalysisCache.FileVersion }
    let locators: [String:Locator]
  }

  // Read only under cache pressure, off the audio and UI threads. Old
  // repertoire files have source versions but no cache fingerprints.
  static func stemPins() throws -> StemCache.Pins {
    let fm = FileManager.default
    var result = StemCache.Pins()
    for app in Set([RadioIdentity.folder,"DJ Harness","4-4 radio"]) {
      let memory = fm.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
        .appendingPathComponent(app + "/Music Memory")
      guard fm.fileExists(atPath:memory.path) else { continue }
      let analysis = fm.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent(app + "/Analysis-v1")
      for folder in try fm.contentsOfDirectory(at:memory,includingPropertiesForKeys:nil)
          where folder.pathExtension == "repertoire" {
        let library = folder.deletingPathExtension().deletingPathExtension().lastPathComponent
        let index = analysis.appendingPathComponent(library + "/measurements.plist")
        try collectPins(folder:folder,index:index,into:&result)
      }
    }
    return result
  }

  static func collectPins(folder: URL, index: URL, into pins: inout StemCache.Pins) throws {
    var legacy = [(RadioAnalysisCache.FileVersion,String)]()
    for file in try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
        where file.pathExtension == "plist" {
      try Task.checkCancellation()
      guard let entry = RadioAnalysisCache.read(Entry.self,from:file,maxBytes:2_000_000) else {
        throw PlayerIssue("Could not check saved arrangements before clearing stems.")
      }
      for (id,key) in entry.stemReferences {
        if let digest = entry.stemSources?[id] { pins.paths.insert(digest + "/" + key) }
        else if let version = entry.files[id] { legacy.append((version,key)) }
        else { pins.unresolved.insert(key) }
      }
    }
    if legacy.isEmpty { return }
    let locators = RadioAnalysisCache.read(Index.self,from:index,maxBytes:64_000_000)?.locators ?? [:]
    let byInode = Dictionary(grouping:locators,by:{ $0.value.audio.inode })
    for (version,key) in legacy {
      var found = false
      for (path,locator) in byInode[version.inode] ?? [] where locator.audio == version {
        let url = URL(fileURLWithPath:path)
        guard RadioAnalysisCache.FileVersion(url) == version,
              let digest = try? StemSet.directory(url).lastPathComponent else { continue }
        pins.paths.insert(digest + "/" + key)
        found = true
      }
      if !found { pins.unresolved.insert(key) }
    }
  }
}
