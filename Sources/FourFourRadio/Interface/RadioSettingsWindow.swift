import SwiftUI
import AppKit

@MainActor final class RadioSettingsWindow: ObservableObject {
  static let minimum = NSSize(width: 510, height: 380)
  private weak var window: NSWindow?
  private var defaults: UserDefaults?
  @Published var pane: SettingsPane = .playback {
    didSet { defaults?.set(pane.rawValue, forKey: "lastSettingsPane") }
  }

  func restorePane(in defaults: UserDefaults, requested: SettingsPane?) {
    self.defaults = defaults
    pane = requested ?? SettingsPane(rawValue: defaults.string(forKey: "lastSettingsPane") ?? "") ?? .playback
  }

  func attach(_ window: NSWindow) {
    self.window = window
    window.isMovable = true
    window.styleMask.insert(.resizable)
    window.contentMinSize = Self.minimum
    window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
  }

  func close() { window?.performClose(nil) }
}
