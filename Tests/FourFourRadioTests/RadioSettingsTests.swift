import AppKit
import Testing

@testable import FourFourRadio

struct RadioSettingsTests {
  @Test @MainActor func settingsScrollAndKeepTheModelMenuDuringPlayback() async throws {
    _ = NSApplication.shared
    let suite = "radio-window-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "folderMode")
    let station = Station(defaults: defaults)
    station.applyModel(provider: .openAI, access: .apiKey, profile: "", model: "gpt-6.3-astra",
                       key: "fixture", remember: false)
    let windows = RadioWindows()
    let native = windows.settings(for: station)
    defer { native.close() }
    #expect(native.sheetParent == nil && native.isMovable && native.styleMask.contains(.resizable))
    native.setContentSize(RadioSettingsWindow.minimum)
    try await Task.sleep(for: .milliseconds(80))
    let content = try #require(native.contentView)
    content.layoutSubtreeIfNeeded()
    func descendants(_ view: NSView) -> [NSView] {
      [view] + view.subviews.flatMap(descendants)
    }
    let panes = try #require(descendants(content).compactMap { $0 as? NSTableView }.first { $0.numberOfRows == SettingsPane.allCases.count })
    #expect(panes.selectedRow == 0)
    // The combined playback and appearance pane scrolls at the minimum size.
    #expect(SettingsPane.allCases == [.playback, .library, .model])
    try await Task.sleep(for: .milliseconds(50))
    content.layoutSubtreeIfNeeded()
    let views = descendants(content)
    let scroll = try #require(views.compactMap { $0 as? NSScrollView }.first {
      ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 50
    })
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 95))
    scroll.reflectScrolledClipView(scroll.contentView)
    #expect(scroll.documentVisibleRect.minY >= 90)
    native.setContentSize(NSSize(width: 575, height: 810))
    content.layoutSubtreeIfNeeded()
    #expect(native.contentLayoutRect.height == 810, "frame=\(native.frame), screen=\(String(describing: native.screen?.visibleFrame)), min=\(native.contentMinSize), max=\(native.contentMaxSize)")
    #expect(scroll.contentView.bounds.height > 390)
    let modelRow = try #require(SettingsPane.allCases.firstIndex(of: .model))
    panes.selectRowIndexes(IndexSet(integer: modelRow), byExtendingSelection: false)
    try await Task.sleep(for: .milliseconds(50))
    content.layoutSubtreeIfNeeded()
    let picker = try #require(descendants(content).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Model" })
    let choices = try #require(picker.menu)
    let index = try #require(picker.itemArray.indices.first {
      $0 != picker.indexOfSelectedItem && (picker.itemArray[$0].representedObject as? String)?.isEmpty == false
    })
    let chosen = try #require(picker.itemArray[index].representedObject as? String)
    picker.selectItem(at: index)
    #expect(picker.sendAction(picker.action, to: picker.target))
    for _ in 0..<12 { station.audio.head.position += 0.05 }
    try await Task.sleep(for: .milliseconds(30))
    #expect(picker.menu === choices && picker.selectedItem?.representedObject as? String == chosen)
  }

  @Test @MainActor func settingsShortcutsKeepTheDraftInTheModelPaneAtMinimumSize() async throws {
    _ = NSApplication.shared
    let suite = "radio-settings-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "folderMode")
    let station = Station(defaults: defaults)
    let savedModel = station.model
    let windows = RadioWindows()
    let window = windows.settings(for: station, pane: .model)
    defer { window.close() }
    window.setContentSize(RadioSettingsWindow.minimum)
    let content = try #require(window.contentView)
    func descendants(_ view: NSView) -> [NSView] {
      [view] + view.subviews.flatMap(descendants)
    }
    func select(_ pane: SettingsPane) async throws -> NSPopUpButton? {
      #expect(windows.settings(for: station, pane: pane) === window)
      try await Task.sleep(for: .milliseconds(90))
      content.layoutSubtreeIfNeeded()
      let views = descendants(content)
      let list = try #require(views.compactMap { $0 as? NSTableView }.first {
        $0.numberOfRows == SettingsPane.allCases.count
      })
      #expect(list.selectedRow == SettingsPane.allCases.firstIndex(of: pane))
      #expect(window.contentLayoutRect.size == RadioSettingsWindow.minimum)
      let details = views.compactMap { $0 as? NSScrollView }.filter { $0.contentSize.width > 300 }
      #expect(!details.isEmpty)
      for scroll in details {
        let width = try #require(scroll.documentView?.frame.width)
        #expect(width <= scroll.contentSize.width + 1, "Overflow in \(pane) at minimum size")
      }
      return views.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Model" }
    }
    let picker = try #require(try await select(.model))
    let index = try #require(picker.itemArray.indices.first { $0 != picker.indexOfSelectedItem })
    picker.selectItem(at: index)
    let choice = try #require(picker.selectedItem?.representedObject as? String)
    #expect(picker.sendAction(picker.action, to: picker.target))
    for pane in SettingsPane.allCases where pane != .model {
      let hidden = try await select(pane)
      #expect(hidden == nil)
      #expect(station.model == savedModel && !station.working && station.connectionProgress == nil)
    }
    let restored = try #require(try await select(.model))
    #expect(restored.selectedItem?.representedObject as? String == choice && choice != savedModel)
  }

  @Test @MainActor func djRequestLimitAndModelPaneSurviveClosingSettings() async throws {
    _ = NSApplication.shared
    let suite = "radio-analysis-pane-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "folderMode")
    defaults.set("gpt-6.3-astra", forKey: "model.OpenAI")
    let station = Station(defaults: defaults)
    station.analysisSettings.requests = "101"
    station.applyModel(provider:.openAI,access:.apiKey,profile:"",model:"gpt-6.3-astra",key:"fixture",remember:false)
    station.setDJPolicy(.manual)
    station.analysisSettings.direction = "Unsent draft"
    let first = RadioWindows()
    let original = first.settings(for: station, pane: .model)
    original.close()
    let recreated = RadioWindows()
    let reopened = recreated.settings(for: station)
    defer { reopened.close() }
    try await Task.sleep(for: .milliseconds(100))
    let content = try #require(reopened.contentView)
    content.layoutSubtreeIfNeeded()
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    let views = descendants(content)
    let sidebar = try #require(views.compactMap { $0 as? NSTableView }.first {
      $0.numberOfRows == SettingsPane.allCases.count
    })
    #expect(sidebar.selectedRow == SettingsPane.allCases.firstIndex(of: .model))
    func hasCount() -> Bool {
      descendants(content).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "101" }
    }
    #expect(hasCount())
    for policy in [DJSpending.Policy.discovery,.local,.manual] {
      station.setDJPolicy(policy)
      try await Task.sleep(for:.milliseconds(65))
      content.layoutSubtreeIfNeeded()
      #expect(hasCount() == (policy == .manual))
      #expect(station.analysisSettings.requests == "101")
    }
    #expect(station.analysisSettings.direction == "Unsent draft")
    #expect(!defaults.dictionaryRepresentation().values.contains { $0 as? String == "Unsent draft" })
    _ = recreated.settings(for: station, pane: .playback)
    #expect(defaults.string(forKey: "lastSettingsPane") == SettingsPane.playback.rawValue)
  }

  @Test @MainActor func clipPermissionResetsAcrossBillingChanges() throws {
    let suite = "radio-clip-access-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "folderMode")
    let station = Station(defaults: defaults)
    for mode in [DirectorAccess.apiKey, .account, .apiKey] {
      station.applyModel(provider: .openAI, access: mode, profile: "fixture", model: "gpt-6.3-astra",
                         key: "", remember: false)
      #expect(station.canSendClips == (mode == .apiKey))
      #expect(station.playbackClipSeconds == 0)
      station.setPlaybackClipSeconds(30)
      #expect(station.playbackClipSeconds == (mode == .apiKey ? 30 : 0))
    }
  }
}

extension RadioSettingsTests {
  @Test @MainActor func resyncReadsTheSelectedExportWithoutResettingPlayback() async throws {
    _ = NSApplication.shared
    let suite = "radio-resync-" + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    let fixture = PassageTests()
    let xml = fixture.root.appendingPathComponent("rekordbox.xml")
    let memory = MusicMemory.location(for: xml)
    defer {
      prefs.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: fixture.root)
      try? FileManager.default.removeItem(at: memory)
      try? FileManager.default.removeItem(at: RadioAnalysisCache.forLibrary(memory.deletingPathExtension().lastPathComponent).directory)
    }
    let files = try (1...3).map { i -> URL in
      try fixture.tone("track\(i)", Double(120 * i)).url
    }
    func export(_ count: Int) throws {
      let tracks = files.prefix(count).enumerated().map { index, file in
        """
        <TRACK TrackID="\(index)" Name="Record \(index)" TotalTime="22" AverageBpm="120" Location="\(file.absoluteString)">
          <TEMPO Inizio="0" Bpm="120" Battito="1"/>
        </TRACK>
        """
      }
      let data = "<DJ_PLAYLISTS><COLLECTION>" + tracks.joined() + "</COLLECTION></DJ_PLAYLISTS>"
      try data.write(to: xml, atomically: true, encoding: .utf8)
    }
    try export(2)
    prefs.set(xml.path, forKey: "database")
    let output = RouteFixture([RouteFixture.local]).output()
    defer { output.setPlaying(false) }
    let station = Station(defaults: prefs, output: output)
    try await fixture.waitFor { station.catalog.graph.count == 2 }
    station.lines = [ChatLine(listener: true, text: "Keep this set")]
    station.researchBudget.stop()
    output.enqueue(station.catalog.songs, replace: true, start: true)
    try await fixture.waitFor { station.audio.playing && station.audio.upcoming.count == 1 }
    let play = try #require(station.audio.head.playID)
    let position = station.audio.head.position
    let windows = RadioWindows()
    let window = windows.settings(for: station, pane: .library)
    defer { window.close() }
    window.alphaValue = 0
    window.setContentSize(RadioSettingsWindow.minimum)
    window.orderBack(nil)
    try await Task.sleep(for: .milliseconds(150))
    let content = try #require(window.contentView)
    content.layoutSubtreeIfNeeded()
    func buttons(_ view: NSView) -> [NSButton] {
      if let button = view as? NSButton { return [button] }
      return view.subviews.flatMap(buttons)
    }
    // The first action just below the source selector must be visible without scrolling.
    // SwiftUI draws these NSButton titles separately from their AppKit cells.
    let control = buttons(content).filter { !($0 is NSPopUpButton) && !$0.isHiddenOrHasHiddenAncestor }
      .max { $0.accessibilityFrame().midY < $1.accessibilityFrame().midY }
    let button = try #require(control)
    let bounds = button.accessibilityFrame()
    #expect(window.frame.contains(bounds))
    try export(3)
    button.performClick(nil)
    try await fixture.waitFor { !station.indexing && station.catalog.graph.count == 3 }
    #expect(station.catalog.byID["2"]?.title == "Record 2")
    #expect(station.libraryStatus.contains("Updated"))
    try "invalid".write(to: xml, atomically: true, encoding: .utf8)
    station.resyncLibrary()
    try await fixture.waitFor { !station.indexing }
    #expect(station.libraryStatus.contains("Keeping the previous library"))
    #expect(station.catalog.songs.count == 3 && station.catalog.memoryURL == memory)
    #expect(station.lines.first?.text == "Keep this set" && station.researchBudget.disabled)
    #expect(station.audio.playing && station.audio.head.playID == play)
    #expect(station.audio.head.position > position && station.audio.upcoming.map(\.id) == ["1"])
  }
}
