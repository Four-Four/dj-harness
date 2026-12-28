import AppKit
import SwiftUI

@MainActor final class RadioWindows: NSObject, ObservableObject, NSWindowDelegate {
  private let settingsHost = RadioSettingsWindow()
  private var settingsWindow: NSWindow?
  private var conversationWindow: NSWindow?
  private var recordingsWindow: NSWindow?

  static func confirmNewChat(_ station: Station) {
    guard let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil else { return }
    let alert = NSAlert()
    alert.messageText = "Start a new chat?"
    alert.informativeText = "This clears the chat, DJ plan and queue. Playback continues. A new set starts here. Previous sets, play history and DJ activity stay available."
    alert.addButton(withTitle: "New Chat")
    alert.addButton(withTitle: "Cancel")
    alert.beginSheetModal(for: window) { response in
      if response == .alertFirstButtonReturn { station.newChat() }
    }
  }

  private func window<Content: View>(_ title: String, size: NSSize, minimum: NSSize,
                                     content: Content) -> NSWindow {
    let host = NSHostingController(rootView: content)
    host.sizingOptions = []
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.title = title
    window.contentViewController = host
    window.setContentSize(size)
    window.contentMinSize = minimum
    window.center()
    window.setFrameAutosaveName(RadioIdentity.folder + " " + title)
    window.delegate = self
    return window
  }

  func settings(for station: Station, pane: SettingsPane? = nil) -> NSWindow {
    if let settingsWindow {
      if let pane { settingsHost.pane = pane }
      return settingsWindow
    }
    settingsHost.restorePane(in: station.defaults, requested: pane)
    let created = window("Settings", size: NSSize(width: 710, height: 480),
                         minimum: RadioSettingsWindow.minimum,
                         content: Preferences(station: station, settingsWindow: settingsHost).defaultAppStorage(station.defaults))
    settingsHost.attach(created)
    settingsWindow = created
    return created
  }

  func openSettings(_ station: Station, pane: SettingsPane? = nil) {
    let window = settings(for: station, pane: pane)
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
  }

  @discardableResult
  func openConversation(_ logs: DirectorConversations, tab: DirectorConversations.Tab? = nil) -> NSWindow {
    if let tab { logs.tab = tab }
    else if conversationWindow == nil { logs.tab = logs.initialTab }
    let window = conversationWindow ?? self.window("DJ Activity",
      size: NSSize(width: 655, height: 640), minimum: NSSize(width: 450, height: 315),
      content: DirectorConversationView(conversations: logs))
    conversationWindow = window
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    return window
  }

  @discardableResult
  func openRecordings(_ station: Station) -> NSWindow {
    let window = recordingsWindow ?? self.window("Recordings",
      size:NSSize(width:900,height:590),minimum:NSSize(width:720,height:420),
      content:RecordingsBrowser(station:station))
    recordingsWindow = window
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    return window
  }

  func windowWillClose(_ notification: Notification) {
    if notification.object as? NSWindow === recordingsWindow { recordingsWindow = nil }
    if notification.object as? NSWindow === conversationWindow { conversationWindow = nil }
    else if notification.object as? NSWindow === settingsWindow { settingsWindow = nil }
  }
}
