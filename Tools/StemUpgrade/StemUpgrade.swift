// SPDX-License-Identifier: MIT
import SwiftUI
import AppKit
import AVFoundation

@MainActor
final class Upgrade: NSObject, NSApplicationDelegate, ObservableObject {
  @Published var inventory = Inventory()
  @Published var model = StemSet.preferred.model
  @Published var state = "Checking the cache…"
  @Published var busy = true
  @Published var working = false
  @Published var pause = false
  @Published var failures = [String]()
  @Published var estimate = ""
  private var task: Task<Void,Never>?
  private var quitting = false
  private var window: NSWindow?
  private var activity: NSObjectProtocol?
  static let report = StemWorker.root.appendingPathComponent("upgrade.log")
  var choice: StemSet { model == .fine ? .fine : .bs }
  var total: Int { inventory.items.count }
  var ready: Int { total-inventory.pending(choice).count }
  var bytesRemaining: Int64 { inventory.pending(choice).reduce(0) { $0+$1.size(choice) } }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let window = NSWindow(contentViewController:NSHostingController(rootView:Panel(session:self)))
    window.title = "Stem Upgrade"
    window.styleMask = [.titled,.closable,.miniaturizable]
    window.center()
    window.makeKeyAndOrderFront(nil)
    self.window = window
    let args = ProcessInfo.processInfo.arguments
    if args.contains("--ft") { model = .fine }
    if args.contains("--bs") { model = .bs }
    scan(start:args.contains("--start"))
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard busy, let task else { return .terminateNow }
    quitting = true
    task.cancel()
    return .terminateLater
  }

  func log(_ message: String) {
    let text = Date().ISO8601Format()+"  "+message.replacingOccurrences(of:"\n",with:" ")+"\n"
    let url = Self.report
    if !FileManager.default.fileExists(atPath:url.path) {
      _ = FileManager.default.createFile(atPath:url.path,contents:nil,attributes:[.posixPermissions:0o600])
    }
    guard let file = try? FileHandle(forWritingTo:url) else { return }
    defer { try? file.close() }
    _ = try? file.seekToEnd()
    try? file.write(contentsOf:Data(text.utf8))
  }

  func scan(start: Bool) {
    busy = true
    estimate = ""
    failures = []
    state = "Checking the cache…"
    task = Task {
      defer {
        busy = false
        working = false
        pause = false
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        task = nil
        if quitting { NSApp.reply(toApplicationShouldTerminate:true) }
      }
      do {
        let check = Task.detached(priority:.utility) { try Inventory.scan() }
        inventory = try await withTaskCancellationHandler(operation:{ try await check.value },onCancel:{ check.cancel() })
        try Task.checkCancellation()
        guard total > 0 else { state = "No matching local recordings found."; return }
        let set = choice
        let todo = inventory.pending(set)
        state = todo.isEmpty ? "All available recordings are ready." : "Ready to upgrade."
        guard start, !todo.isEmpty else { return }
        guard set.model.ready else { state = "Install \(set.name) before starting."; return }
        log("Start \(set.name) · \(ready)/\(total) ready · \(inventory.missing.count) unavailable")
        for key in inventory.missing { log("Unavailable · "+key) }
        working = true
        activity = ProcessInfo.processInfo.beginActivity(options:.userInitiatedAllowingIdleSystemSleep,
          reason:"Separating local recordings")
        let began = Date()
        var written: Int64 = 0
        for item in todo {
          try Task.checkCancellation()
          if pause { state = "Paused. Resume when ready."; log("Paused"); return }
          state = item.title
          log("Processing · "+item.title)
          do {
            let bytes = try await Self.convert(item,set)
            try Task.checkCancellation()
            if let i = inventory.items.firstIndex(where:{ $0.url == item.url }) {
              inventory.items[i].existing.insert(set.key)
            }
            written += bytes
            inventory.cachedBytes += bytes
            let minutes = Int(ceil(Date().timeIntervalSince(began)*Double(bytesRemaining)/Double(max(1,written))/60))
            if minutes > 0 { estimate = minutes >= 60 ? "About \(minutes/60) h \(minutes%60) min left" : "About \(minutes) min left" }
            log("Ready \(ready)/\(total) · \(item.title) · \(estimate)")
          } catch is CancellationError { throw CancellationError() }
          catch let issue as StemBudget.Capacity {
            state = issue.localizedDescription
            log(state)
            return
          } catch {
            failures.append(item.title)
            log("Failed · \(item.title) · \(error.localizedDescription)")
            if failures.count == 3 && written == 0 {
              state = "Three jobs failed. Check the log before retrying."
              return
            }
          }
          // Give queued requests from a live DJ session first use of the next slot.
          try await Task.sleep(for:.milliseconds(450))
        }
        state = failures.isEmpty ? "Upgrade complete." : "Finished with \(failures.count) errors. Start again to retry."
        log(state)
      } catch is CancellationError { log("Stopped") }
      catch { state = error.localizedDescription; log(state) }
    }
  }

  nonisolated static func convert(_ item: Inventory.Item,_ set: StemSet) async throws -> Int64 {
    guard Inventory.fingerprints(item.url).contains(item.fingerprint) else {
      throw PlayerIssue("The recording changed after the scan.")
    }
    try await StemWorker.render(item.url,set)
    let hit = try StemSet.open(set.key,item.url)
    return try hit.files.values.reduce(0) { sum,url in
      let info = try url.resourceValues(forKeys:[.fileAllocatedSizeKey,.fileSizeKey])
      return sum + Int64(info.fileAllocatedSize ?? info.fileSize ?? 0)
    }
  }
}

struct Panel: View {
  @ObservedObject var session: Upgrade
  func gb(_ bytes: Int64) -> String { String(format:"%.1f GB",Double(bytes)/1e9) }

  var body: some View {
    VStack(alignment:.leading,spacing:20) {
      HStack(spacing:12) {
        Image(systemName:"waveform.badge.plus").font(.system(size:29)).foregroundStyle(.teal)
        VStack(alignment:.leading,spacing:3) {
          Text("Upgrade cached stems").font(.title2.weight(.semibold))
          Text("Original stems stay available in DJ Harness.").foregroundStyle(.secondary)
        }
      }
      Picker("Separator",selection:$session.model) {
        Text("HTDemucs FT").tag(StemSet.Model.fine)
        Text("BS-RoFormer").tag(StemSet.Model.bs)
      }.labelsHidden().pickerStyle(.segmented).disabled(session.busy)
      VStack(alignment:.leading,spacing:9) {
        HStack {
          Text("\(session.ready) of \(session.total) ready").fontWeight(.semibold)
          Spacer()
          if session.working { Text(session.estimate).foregroundStyle(.secondary) }
        }.monospacedDigit()
        ProgressView(value:Double(session.ready),total:Double(max(1,session.total))).tint(.teal)
        Text(session.state).lineLimit(1).truncationMode(.middle).help(session.state)
        if !session.inventory.missing.isEmpty {
          Text("\(session.inventory.missing.count) unavailable. See the log for details.").foregroundStyle(.secondary)
        }
      }
      HStack {
        Text("Cache  \(gb(session.inventory.cachedBytes)) / \(StemBudget.selectedGB()) GB")
        Spacer()
        Text("Remaining  ≈ \(gb(session.bytesRemaining))")
      }.font(.callout).foregroundStyle(.secondary).monospacedDigit()
      Divider()
      HStack {
        Button("Show log") { NSWorkspace.shared.activateFileViewerSelecting([Upgrade.report]) }
        Spacer()
        if session.working {
          Button(session.pause ? "Keep running" : "Pause after this track") { session.pause.toggle() }
        } else {
          Button("Rescan") { session.scan(start:false) }.disabled(session.busy)
          Button(session.ready > 0 ? "Resume" : "Start") { session.scan(start:true) }
            .keyboardShortcut(.defaultAction).disabled(session.busy || session.ready == session.total)
        }
      }
    }.padding(24).frame(width:490)
  }
}

@main
struct StemUpgrade {
  @MainActor static func main() async throws {
    let args = ProcessInfo.processInfo.arguments
    if args.contains("--scan") || args.contains("--test") {
      let inventory = try await Task.detached { try Inventory.scan() }.value
      let set = args.contains("--ft") ? StemSet.fine : (args.contains("--bs") ? StemSet.bs : StemSet.preferred)
      let pending = inventory.pending(set)
      print("Matched",inventory.items.count,"Missing",inventory.missing.count,"Pending",pending.count,
            "Bytes",pending.reduce(Int64(0)) { $0+$1.size(set) },"Cache",inventory.cachedBytes)
      if args.contains("--test"), let item = pending.min(by:{ $0.bytes < $1.bytes }) {
        guard set.model.ready else { throw PlayerIssue("Missing model files.") }
        print("Testing",item.title,set.name)
        let bytes = try await Upgrade.convert(item,set)
        let files = try StemSet.open(set.key,item.url).files
        let input = try PCMReader(item.url)
        var stamp: [String:Date] = [:]
        for (part,file) in files {
          let sample = try PCMReader(file)
          guard input.length == sample.length, input.processingFormat.sampleRate == sample.processingFormat.sampleRate else {
            throw PlayerIssue("Unexpected output format.")
          }
          stamp[part] = try file.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
        }
        _ = try await Upgrade.convert(item,set)
        for (part,file) in files {
          guard try file.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate == stamp[part] else {
            throw PlayerIssue("Cache resume check failed.")
          }
        }
        print("Passed",files.count,"parts",input.length,"frames",bytes,"bytes. Second run reused all files.")
      }
      return
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = Upgrade()
    app.delegate = delegate
    let menu = NSMenu()
    let button = menu.addItem(withTitle:"Stem Upgrade",action:nil,keyEquivalent:"")
    let file = NSMenu()
    file.addItem(withTitle:"Quit Stem Upgrade",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
    button.submenu = file
    app.mainMenu = menu
    withExtendedLifetime(delegate) { app.run() }
  }
}
