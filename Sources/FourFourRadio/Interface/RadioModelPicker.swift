import SwiftUI
import AppKit

// Keep the same AppKit menu alive while the listener is browsing a long account catalog.
struct RadioModelPicker: NSViewRepresentable {
  let options: [ChatModel]
  @Binding var selection: String
  let loading: Bool

  final class Coordinator: NSObject {
    var selection: Binding<String>
    var options: [ChatModel] = []
    init(_ selection: Binding<String>) { self.selection = selection }
    @objc func choose(_ sender: NSPopUpButton) {
      if let id = sender.selectedItem?.representedObject as? String { selection.wrappedValue = id }
    }
  }
  func makeCoordinator() -> Coordinator { Coordinator($selection) }
  func makeNSView(context: Context) -> NSPopUpButton {
    let button = NSPopUpButton()
    button.setAccessibilityLabel("Model")
    button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    button.target = context.coordinator
    button.action = #selector(Coordinator.choose(_:))
    return button
  }
  func updateNSView(_ button: NSPopUpButton, context: Context) {
    let coordinator = context.coordinator
    coordinator.selection = $selection
    var seen = Set<String>()
    var items = options.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    if !selection.isEmpty && !seen.contains(selection) {
      items.insert(ChatModel(id: selection, name: selection), at: 0)
    }
    if selection.isEmpty {
      items.insert(ChatModel(id: "", name: loading ? "Loading models…" : "Select a model"), at: 0)
    }
    if coordinator.options != items {
      let menu = NSMenu()
      for item in items {
        let entry = NSMenuItem(title: item.name, action: nil, keyEquivalent: "")
        entry.representedObject = item.id
        menu.addItem(entry)
      }
      button.menu = menu
      coordinator.options = items
    }
    if let index = items.firstIndex(where: { $0.id == selection }), button.indexOfSelectedItem != index {
      button.selectItem(at: index)
    }
    button.isEnabled = !loading && !options.isEmpty
  }
}
