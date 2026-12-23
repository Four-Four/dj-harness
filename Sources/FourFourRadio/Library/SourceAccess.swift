import Foundation

/// Retain access to only the URLs chosen in the app’s open panels.
@MainActor final class SourceAccess {
  private let defaults: UserDefaults
  private var active: [String: URL] = [:]
  init(defaults: UserDefaults) { self.defaults = defaults }
  func remember(_ url: URL, for key: String) throws {
    let data = try url.bookmarkData(
      options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    defaults.set(data, forKey: key + ".bookmark")
    defaults.set(url.path, forKey: key)
    hold(url, for: key)
  }
  func url(for key: String) -> URL? {
    if let current = active[key] { return current }
    var stale = false
    if let data = defaults.data(forKey: key + ".bookmark"),
      let url = try? URL(
        resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil,
        bookmarkDataIsStale: &stale)
    {
      hold(url, for: key)
      if stale { try? remember(url, for: key) }
      return url
    }
    return defaults.string(forKey: key).map { URL(fileURLWithPath: $0) }
  }
  private func hold(_ url: URL, for key: String) {
    active.removeValue(forKey: key)?.stopAccessingSecurityScopedResource()
    if url.startAccessingSecurityScopedResource() { active[key] = url }
  }
}
