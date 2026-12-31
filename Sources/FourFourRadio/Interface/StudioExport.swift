// SPDX-License-Identifier: MIT
import SwiftUI

struct StudioExport: View {
  let show: PerformanceLog.Show
  @Environment(\.dismiss) private var dismiss
  @State private var versions = [SetStudio.Version]()
  @State private var selected: UUID?
  @State private var channels = true
  @State private var job: Task<Void,Never>?
  @State private var progress = 0.0
  @State private var error: String?
  @State private var destination: URL?
  var body: some View {
    VStack(alignment:.leading,spacing:14) {
      Text("Studio").font(.title2.bold())
      Text(show.file).lineLimit(1).truncationMode(.middle)
      Picker("Mix",selection:$selected) {
        Text("Original").tag(UUID?.none)
        ForEach(versions) { version in
          Text(version.name+" · "+version.saved.formatted(date:.abbreviated,time:.shortened)).tag(Optional(version.id))
        }
      }.disabled(job != nil)
      Toggle("Include four decks, sampler and shared effects",isOn:$channels).disabled(job != nil)
      Text("Exports aligned stereo WAV files at 48 kHz. Ask the DJ in chat to change a section or save another ending. Your original stays intact.")
        .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
      if job != nil { ProgressView(value:progress) }
      if let error { Text(error).foregroundStyle(.red) }
      HStack {
        if let destination {
          Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([destination]) }
        }
        Spacer()
        if let job { Button("Cancel") { job.cancel() } }
        else {
          Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
          Button("Export…") { export() }.keyboardShortcut(.defaultAction)
        }
      }
    }.frame(width:430).padding(24).interactiveDismissDisabled(job != nil)
    .task {
      let current = show
      do { versions = try await Task.detached { try SetStudio(current).versions() }.value }
      catch { self.error = error.localizedDescription }
    }
  }
  private func export() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.prompt = "Export"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    progress = 0
    destination = nil
    error = nil
    let current = show, version = versions.first { $0.id == selected }, split = channels
    let task = Task.detached(priority:.utility) {
      try SetStudio(current).export(version,to:url,channels:split) { percent in
        Task { @MainActor in self.progress = percent }
      }
    }
    job = Task {
      defer { job = nil }
      do {
        destination = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
      } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }
  }
}

struct StudioCaptureSwitch: View {
  @ObservedObject var recording: StationRecording
  var body: some View {
    SettingsSwitch(title:"Save separate channels for Studio",
      detail:"Keeps editable audio next to each new WAV. Allow about 1.4 GB per active stereo channel per hour.",
      isOn:$recording.multitrack)
  }
}
