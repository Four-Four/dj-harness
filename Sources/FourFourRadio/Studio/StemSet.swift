// SPDX-License-Identifier: MIT
import Foundation
import CryptoKit

/// A handle is scoped to one source fingerprint. Paths and executable names
/// are never supplied by the model. Changing a model revision invalidates
/// only the corresponding cache, including any former time-window handles.
struct StemSet: Codable, Equatable, Sendable {
  enum Model: String, Codable, CaseIterable, Sendable {
    case fine = "htdemucs_ft", mel = "mel_roformer", bs = "bs_roformer", sam = "sam_audio"

    var revision: String {
      switch self {
      case .fine: "iky1e-3ff2e582"
      case .mel: "zfturbo-01bef2da"
      case .bs: "sw-24e7d35e"
      case .sam: "large-fp16-110947e6"
      }
    }
    var parts: [String] {
      switch self {
      case .fine: ["vocals","drums","instruments","bass"]
      case .mel: ["vocals","instrumental"]
      case .bs: Model.fine.parts + ["guitar","piano","other"]
      case .sam: ["target"]
      }
    }
    var ready: Bool {
      let root = StemWorker.root
      return FileManager.default.isExecutableFile(atPath:StemWorker.python.path)
        && FileManager.default.isReadableFile(atPath:root.appendingPathComponent(rawValue + "/ready-" + revision).path)
        && FileManager.default.isReadableFile(atPath:StemWorker.script.path)
    }
  }

  let model: Model
  let target: String?
  let start: Double?
  let seconds: Double?

  static let fine = StemSet(whole:.fine)
  static let bs = StemSet(whole:.bs)
  static let preferred = bs

  var name: String {
    switch model {
    case .fine: "HTDemucs FT"
    case .bs: "BS-RoFormer"
    case .mel: "Mel-Band RoFormer"
    case .sam: "SAM Audio"
    }
  }
  static var automatic: Self? {
    [bs,fine].first { $0.model.ready }
  }
  static func best(_ url: URL) -> Cached? {
    // A library scan visits every local file. Resolve each fingerprint once,
    // including the common case where neither model has run for this file.
    guard let folder = try? directory(url), FileManager.default.fileExists(atPath:folder.path) else { return nil }
    if let hit = try? read(preferred.key,in:folder) { return hit }
    return try? read(fine.key,in:folder)
  }

  // A vocal pair or a short window is not a four-lane source for a full lead.
  static func leadSets(_ url: URL) -> [String] {
    guard let folder = try? directory(url), FileManager.default.fileExists(atPath:folder.path) else { return [] }
    return [preferred,fine].compactMap { try? read($0.key,in:folder).spec.key }
  }
  private init(whole: Model) {
    model = whole
    start = nil
    seconds = nil
    target = nil
  }

  static let parts = Array(Set(Model.allCases.flatMap(\.parts))).sorted()
  static let folder = FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0]
    .appendingPathComponent("DJ Harness/Separations/v1",isDirectory:true)

  init(_ args: Object) throws {
    guard let raw = args["model"] as? String, let kind = Model(rawValue:raw) else {
      throw PlayerIssue("Use htdemucs_ft, mel_roformer, bs_roformer or sam_audio.")
    }
    model = kind
    target = (args["target"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines)
    struct Window: Decodable { var start_seconds, seconds: Double? }
    guard let window = try? JSONDecoder().decode(Window.self,from:JSONSerialization.data(withJSONObject:args)) else {
      throw PlayerIssue("Use numeric start_seconds and seconds.")
    }
    start = window.start_seconds
    seconds = window.seconds
    if kind == .sam {
      guard let target, (1...180).contains(target.unicodeScalars.count), !target.contains(where:\.isNewline),
            start != nil else { throw PlayerIssue("SAM Audio needs target, start_seconds and seconds.") }
    } else if args["target"] != nil { throw PlayerIssue("Only sam_audio takes a target description.") }
    if args["start_seconds"] != nil || args["seconds"] != nil {
      guard let start, let seconds, (0...86400).contains(start), (0.1...24).contains(seconds) else {
        throw PlayerIssue("Supply both start_seconds and seconds (0.1–24) or omit both for a whole track.")
      }
    }
  }

  private static let hex = Array("0123456789abcdef".utf8)
  private static func hash(_ text: String) -> String {
    var bytes = [UInt8]()
    bytes.reserveCapacity(64)
    for byte in SHA256.hash(data:Data(text.utf8)) {
      bytes.append(hex[Int(byte >> 4)])
      bytes.append(hex[Int(byte & 15)])
    }
    return String(decoding:bytes,as:UTF8.self)
  }

  private static let bsKey = bs.makeKey()
  private static let fineKey = fine.makeKey()
  var key: String {
    if self == Self.bs { return Self.bsKey }
    if self == Self.fine { return Self.fineKey }
    return makeKey()
  }
  private func makeKey() -> String {
    let revision = model.rawValue + "-" + model.revision
    let signature = "\(revision)/\(start?.bitPattern ?? 0)/\(seconds?.bitPattern ?? 0)/\(target ?? "")"
    return model.rawValue + "-" + Self.hash(signature).prefix(20)
  }
  var info: Object {
    var row: Object = ["stem_set":key,"model":model.rawValue,"stems":model.parts]
    row["target"] = target
    row["start_seconds"] = start
    row["seconds"] = seconds
    return row
  }

  func check(_ from: Double, _ through: Double) throws {
    if let start, let seconds, from < start-0.0001 || through > start+seconds+0.0001 {
      throw PlayerIssue("This stem_set covers \(start) to \(start+seconds)s. Request a wider window or move the cue.")
    }
  }

  static func directory(_ url: URL, root: URL = folder) throws -> URL {
    let file = url.resolvingSymlinksInPath()
    let a = try FileManager.default.attributesOfItem(atPath:file.path)
    guard let size = a[.size] as? NSNumber, let inode = a[.systemFileNumber] as? NSNumber,
          let time = a[.modificationDate] as? Date else { throw PlayerIssue("Recording unavailable.") }
    return root.appendingPathComponent(hash("\(file.path)/\(size)/\(inode)/\(time.timeIntervalSince1970.bitPattern)"),isDirectory:true)
  }

  struct Cached {
    let spec: StemSet
    let files: [String:URL]
  }
  static func open(_ key: String, _ url: URL, root: URL = folder) throws -> Cached {
    guard key.utf8.count < 60, key.range(of:#"^[a-z_]+-[a-f0-9]{20}$"#,options:.regularExpression) != nil else {
      throw PlayerIssue("Supply a stem_set returned by request_stems or layer_sources.")
    }
    return try read(key,in:directory(url,root:root))
  }
  private static func read(_ key: String, in folder: URL) throws -> Cached {
    let path = folder.appendingPathComponent(key)
    let manifest = path.appendingPathComponent("set.json")
    guard let meta = try? FileManager.default.attributesOfItem(atPath:manifest.path),
          meta[.type] as? FileAttributeType == .typeRegular, let bytes = meta[.size] as? NSNumber, bytes.intValue <= 4096,
          let data = try? Data(contentsOf:manifest),
          let spec = try? JSONDecoder().decode(Self.self,from:data), spec.key == key else {
      throw PlayerIssue("No such stem_set for this recording. Check layer_sources or request it again.")
    }
    var files = [String:URL]()
    for part in spec.model.parts {
      let file = path.appendingPathComponent(part+".wav")
      guard let attributes = try? FileManager.default.attributesOfItem(atPath:file.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            FileManager.default.isReadableFile(atPath:file.path) else {
        throw PlayerIssue("Incomplete stem_set. Request it again.")
      }
      files[part] = file
    }
    return Cached(spec:spec,files:files)
  }

  static func list(_ url: URL) -> [Object] {
    guard let folder = try? directory(url),
          let names = try? FileManager.default.contentsOfDirectory(atPath:folder.path) else { return [] }
    return names.sorted().compactMap { try? open($0,url).spec.info }
  }
}
