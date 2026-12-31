import AppKit
import RadioBackend
import SwiftUI

@MainActor final class StationRecording: ObservableObject {
  struct Receipt: Identifiable {
    let id = UUID()
    let url: URL?
    let error: String?
  }

  private let writer: RadioMixRecorder
  private let preferences: UserDefaults
  @Published var multitrack: Bool {
    didSet { preferences.set(multitrack,forKey:"saveStudioChannels") }
  }
  @Published private(set) var active: URL?
  @Published private(set) var armed = false
  @Published private(set) var saving = false
  @Published var receipt: Receipt?
  var duration: Double { writer.duration }

  private let log: PerformanceLog?
  var library: URL? {
    didSet {
      // Keep writing the WAV, but never register one library's audio in another.
      if active != nil && oldValue != library { log?.finish(success:false) }
    }
  }
  init(_ writer: RadioMixRecorder, log: PerformanceLog? = nil, preferences:UserDefaults = .standard) {
    self.writer = writer
    self.log = log
    self.preferences = preferences
    multitrack = preferences.bool(forKey:"saveStudioChannels")
  }

  func toggle(in directory: URL? = nil) {
    if active != nil { stop() } else { start(in:directory) }
  }

  func start(in directory: URL? = nil) {
    guard active == nil, !saving else { return }
    receipt = nil
    do {
      let files = FileManager.default
      let folder = try directory ?? files.url(for:.musicDirectory,in:.userDomainMask,
                                             appropriateFor:nil,create:true)
        .appendingPathComponent(RadioIdentity.folder + " Recordings",isDirectory:true)
      try files.createDirectory(at:folder,withIntermediateDirectories:true)
      let date = DateFormatter()
      date.locale = Locale(identifier:"en_US_POSIX")
      date.dateFormat = "yyyy-MM-dd HH.mm.ss"
      let url = folder.appendingPathComponent(RadioIdentity.folder + " \(date.string(from:Date())) \(UUID().uuidString.prefix(6)).wav")
      log?.begin(url,library:library,multitrack:multitrack)
      try writer.start(at:url,rate:MixDeck.hz,onFirstWrite:{ [weak self] in
        DispatchQueue.main.async { [weak self] in
          guard self?.active == url else { return }
          self?.armed = false
        }
      },onError:{ [weak self] error in
        DispatchQueue.main.async { [weak self] in self?.finished(url,error:error.localizedDescription) }
      })
      armed = true
      active = url
    } catch {
      log?.finish(success:false)
      receipt = .init(url:nil,error:error.localizedDescription)
    }
  }

  func stop() {
    guard let url = active, !saving else { return }
    saving = true
    writer.finish { [weak self] error in
      DispatchQueue.main.async { [weak self] in self?.finished(url,error:error) }
    }
  }

  private func finished(_ url: URL, error: String?) {
    guard url == active else { return }
    // Start and finish arrive in file-queue order, including when Stop
    // itself drains the first buffer. Never offer a file for an unused arm.
    let captured = !armed
    log?.finish(success:captured && error == nil)
    saving = false
    armed = false
    active = nil
    if captured || error != nil { receipt = .init(url:captured ? url : nil,error:error) }
  }

  func finishBeforeQuit() {
    if active != nil { writer.finishBeforeQuit(); log?.finish(success:writer.duration > 0,wait:true) }
  }
}

struct RecordControl: View {
  @ObservedObject var recording: StationRecording
  let playing: Bool
  let compact: Bool
  private var active: Bool { recording.active != nil }
  private var label: String {
    if recording.saving { return "Saving recording" }
    if recording.armed { return "Recording armed. Click to cancel before playback starts." }
    if active { return "Stop recording and save WAV" }
    return playing ? "Record the mix to your Music folder" : "Record when playback starts"
  }

  var body: some View {
    Button {
      recording.toggle()
    } label: {
      HStack(spacing:5) {
        Image(systemName:recording.armed ? "record.circle.fill" : active ? "stop.circle.fill" : "record.circle")
          .font(.system(size:15,weight:.medium)).foregroundStyle(.red)
        if recording.armed && !compact {
          Text("ARMED").tracking(0.5).foregroundStyle(.red)
        } else if active && !compact {
          TimelineView(.periodic(from:.now,by:1)) { _ in
            Text(recording.saving ? "Saving…" : radioTime(recording.duration))
              .monospacedDigit().foregroundStyle(.primary)
          }
          if !playing && !recording.saving { Image(systemName:"pause.fill").font(.system(size:9)) }
        } else if !compact { Text("REC").tracking(0.5).foregroundStyle(.secondary) }
      }
      .font(.system(size:11,weight:.semibold)).fixedSize()
      .padding(.horizontal,3).frame(height:21).contentShape(Rectangle())
    }
    .buttonStyle(.plain).radioHover(radius:5)
    .disabled(recording.saving)
    .accessibilityLabel(label).help(label)
    .popover(item:$recording.receipt,arrowEdge:.top) { result in
      VStack(alignment:.leading,spacing:10) {
        Label(result.error == nil ? "Recording saved" : "Recording stopped",
              systemImage:result.error == nil ? "checkmark.circle" : "exclamationmark.triangle")
          .font(.headline)
        if let error = result.error { Text(error).fixedSize(horizontal:false,vertical:true) }
        if let url = result.url {
          Text(url.lastPathComponent).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
        HStack {
          Button("Done") { recording.receipt = nil }
          Spacer()
          if let url = result.url {
            Button("Show in Finder") {
              recording.receipt = nil
              NSWorkspace.shared.activateFileViewerSelecting([url])
            }.buttonStyle(.borderedProminent)
          }
        }
      }.buttonStyle(.bordered).frame(width:280).padding(16)
    }
  }
}
