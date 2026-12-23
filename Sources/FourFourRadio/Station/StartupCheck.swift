import AppKit

extension AppDelegate {
  // Run in the real app scene, after NSApplicationMain. --self-test deliberately
  // exits before SwiftUI builds the first window, so it cannot cover this path.
  @MainActor func checkStartup() {
    Task { @MainActor in
      guard Bundle.main.bundleIdentifier == RadioIdentity.namespace,
            Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String == RadioIdentity.title,
            RadioBrand.icon != nil else {
        fputs("Startup check failed. Check the app identity and mixer icon.\n", stderr)
        exit(EXIT_FAILURE)
      }
      var visibleTicks = 0
      for _ in 0..<300 {
        try await Task.sleep(for: .milliseconds(100))
        guard let station, let window = NSApp.windows.first(where: {
          $0.title == RadioIdentity.title && $0.isVisible && !$0.isMiniaturized
        }), let content = window.contentView, !content.bounds.isEmpty else {
          visibleTicks = 0
          continue
        }
        content.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        visibleTicks += 1
        guard visibleTicks >= 30, !station.indexing, !station.audio.playing,
              station.catalog.songs.isEmpty || station.catalog.graph.count > 0 else { continue }
        let menu = NSApp.mainMenu?.items.contains {
          $0.submenu?.item(withTitle: "DJ Activity") != nil
        } == true
        guard menu else { continue }
        print("PASS: station window, Window menu and main event loop. " +
              "\(station.catalog.songs.count) playable tracks, \(station.catalog.graph.count) indexed.")
        exit(EXIT_SUCCESS)
      }
      let menu = NSApp.mainMenu?.items.contains {
        $0.submenu?.item(withTitle: "DJ Activity") != nil
      } == true
      fputs("Startup check failed. Station attached=\(station != nil), visible ticks=\(visibleTicks), " +
            "DJ Activity menu=\(menu), indexing=\(station?.indexing == true), " +
            "playing=\(station?.audio.playing == true), tracks=\(station?.catalog.songs.count ?? 0), " +
            "indexed=\(station?.catalog.graph.count ?? 0).\n", stderr)
      exit(EXIT_FAILURE)
    }
  }
}
