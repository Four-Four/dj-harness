// Adapted from 4/4. See LICENSE and NOTICE.
import Foundation

enum LibraryPaths {

  static func resolvedPath(
    folderPath: String,
    fileName: String,
    cloudContentBaseURLs: [URL]
  ) -> String {
    if let relativePath = cloudRelativePath(folderPath), !cloudContentBaseURLs.isEmpty {
      for base in cloudContentBaseURLs {
        guard let candidate = safeDescendant(relativePath, of: base) else { continue }
        if let path = existingAudioPath(candidate, fileName: fileName) { return path }
      }
      if let base = cloudContentBaseURLs.first,
        let candidate = safeDescendant(relativePath, of: base),
        let expected = expectedAudioPath(candidate, fileName: fileName)
      {
        return expected.path
      }
      return ""
    }
    guard folderPath.hasPrefix("/") else { return folderPath }
    let pathURL = URL(fileURLWithPath: folderPath)
    return existingAudioPath(pathURL, fileName: fileName) ?? folderPath
  }

  /// Rekordbox stores artwork as a root-relative `/PIONEER/Artwork/...`
  /// value. Resolve only that subtree beside `master.db`; never treat a
  /// database string as an arbitrary readable filesystem path.
  static func resolvedArtworkPath(_ imagePath: String, databaseURL: URL) -> String {
    let relative = imagePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let components = relative.split(separator: "/")
    guard components.count >= 3,
      components[0].caseInsensitiveCompare("PIONEER") == .orderedSame,
      components[1].caseInsensitiveCompare("Artwork") == .orderedSame
    else { return "" }
    let share = databaseURL.deletingLastPathComponent().appendingPathComponent(
      "share", isDirectory: true)
    return safeDescendant(relative, of: share)?.path ?? ""
  }

  nonisolated static func cloudRelativePath(_ folderPath: String) -> String? {
    let relative = folderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let components = relative.split(separator: "/", omittingEmptySubsequences: false)
    guard !components.isEmpty,
      components.allSatisfy({ component in
        !component.isEmpty
          && component != "."
          && component != ".."
          && !component.contains(where: \.isNewline)
      }),
      let first = components.first,
      first.hasPrefix("contents_")
    else { return nil }
    let identifier = first.dropFirst("contents_".count)
    guard !identifier.isEmpty, identifier.allSatisfy(\.isNumber) else { return nil }
    return components.joined(separator: "/")
  }

  static func safeDescendant(_ relativePath: String, of base: URL) -> URL? {
    let canonicalBase = base.standardizedFileURL.resolvingSymlinksInPath()
    let candidate =
      canonicalBase
      .appendingPathComponent(relativePath)
      .standardizedFileURL
      .resolvingSymlinksInPath()
    guard candidate.path.hasPrefix(canonicalBase.path + "/") else { return nil }
    return candidate
  }

  static func cloudContentBases(for selectedURL: URL) -> [URL] {
    let selected = selectedURL.standardizedFileURL
    if cloudRelativePath(selected.lastPathComponent) != nil {
      return [selected.deletingLastPathComponent()]
    }
    if selected.lastPathComponent.caseInsensitiveCompare("rekordbox") == .orderedSame {
      return [selected]
    }
    let children =
      (try? FileManager.default.contentsOfDirectory(
        at: selected,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
      )) ?? []
    if let rekordbox = children.first(where: {
      $0.lastPathComponent.caseInsensitiveCompare("rekordbox") == .orderedSame
    }) {
      return [rekordbox]
    }
    return [selected]
  }

  private nonisolated static func existingAudioPath(_ url: URL, fileName: String) -> String? {
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
      !isDirectory.boolValue
    {
      return url.path
    }
    if isDirectory.boolValue, let fileName = safeFileName(fileName) {
      let child = url.appendingPathComponent(fileName, isDirectory: false)
      if FileManager.default.fileExists(atPath: child.path) { return child.path }
    }
    return nil
  }

  private nonisolated static func expectedAudioPath(_ url: URL, fileName: String) -> URL? {
    guard url.pathExtension.isEmpty else { return url }
    guard let fileName = safeFileName(fileName) else { return nil }
    return url.appendingPathComponent(fileName, isDirectory: false)
  }

  private nonisolated static func safeFileName(_ fileName: String) -> String? {
    guard !fileName.isEmpty,
      fileName != ".",
      fileName != "..",
      !fileName.contains("/"),
      !fileName.contains(where: \.isNewline)
    else { return nil }
    return fileName
  }

}
