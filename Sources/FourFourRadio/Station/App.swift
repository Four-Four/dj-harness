import AppKit
import Combine
import SwiftUI

// Keep the scene graph stable. The player publishes frequently, including
// several times while its first window is still being installed. Only the
// views that display transport progress need to observe the audio clock.
@MainActor final class RadioAppSession: ObservableObject {
  let station: Station
  let windows: RadioWindows
  @Published private(set) var menuVisible = false

  init(defaults: UserDefaults = .standard) {
    station = Station(defaults: defaults)
    windows = RadioWindows()
    station.$showConnectionMenu.removeDuplicates().dropFirst().assign(to: &$menuVisible)
  }
}

@main struct FourFourRadioApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
  @Environment(\.openWindow) private var openWindow
  @StateObject private var session: RadioAppSession
  init() {
    if ["--self-test", "--library-check", "--connections-pilot", "--folder-check"].contains(
      where: CommandLine.arguments.contains)
    {
      Diagnostics.run()
    }
    _session = StateObject(wrappedValue: RadioAppSession())
  }
  var body: some Scene {
    let station = session.station
    let windows = session.windows
    let _ = delegate.openStation = { [openWindow] in openWindow(id: "station") }
    Window(RadioIdentity.title, id: "station") {
      StationView(station: station, windows: windows)
        .onAppear { delegate.station = station }
    }.commands { RadioCommands(station: station, windows: windows) }
      .defaultSize(width: 820, height: 740)
      .windowResizability(.contentMinSize)
  }
}

private struct RadioCommands: Commands {
  let station: Station
  let windows: RadioWindows

  var body: some Commands {
    CommandGroup(replacing: .newItem) {
      Button("New Chat…") { RadioWindows.confirmNewChat(station) }
        .keyboardShortcut("n", modifiers: .command)
      NotebookMenu(archive: station.setArchive, station: station)
    }
    CommandGroup(replacing: .appSettings) {
      Button("Settings…") { windows.openSettings(station) }.keyboardShortcut(",", modifiers: .command)
    }
    CommandGroup(after: .windowArrangement) {
      Button("Recordings") { windows.openRecordings(station) }
        .keyboardShortcut("r",modifiers:[.command,.shift])
      Button("DJ Activity") { windows.openConversation(station.conversations, tab: .playback) }
    }
  }
}

private struct NotebookMenu: View {
  @ObservedObject var archive: SetArchive
  let station: Station

  var body: some View {
    Menu("Handwritten Set Notes") {
      if archive.sets.isEmpty { Text("Play a record to start a set") }
      ForEach(archive.sets) { set in
        Button(set.label) {
          if let snapshot = archive.sets.first(where: { $0.id == set.id }) {
            station.exportNotes(SetNotes(snapshot))
          }
        }
      }
    }
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  var openStation: (() -> Void)?
  weak var station: Station?
  func applicationWillFinishLaunching(_ notification: Notification) {
    let saved = UserDefaults.standard.string(forKey: RadioAppearance.key) ?? ""
    (RadioAppearance(rawValue: saved) ?? .auto).apply()
  }
  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.regular)
    // A fresh launch can install the menus without restoring a window.
    // Wait one event turn, then request the same single-instance scene.
    DispatchQueue.main.async { [weak self] in
      if self?.station == nil { self?.openStation?() }
    }
    if CommandLine.arguments.contains("--startup-check") {
      checkStartup()
    } else {
      NSApp.activate(ignoringOtherApps: true)
    }
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    station?.connectionInBackground != true
  }
}

extension String { var nonempty: String? { isEmpty ? nil : self } }
