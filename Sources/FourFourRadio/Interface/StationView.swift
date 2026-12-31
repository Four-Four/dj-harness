import SwiftUI

// The output clock updates several times per second. Subscribe to it in
// NowPlayingBar alone so a seek cannot rebuild the editor or move the chat.
struct StationView: View {
  let station: Station
  let windows: RadioWindows
  @Environment(\.colorScheme) private var scheme
  @StateObject private var prompt = PromptDictation()
  @State private var lines: [ChatLine] = []
  @State private var working = false
  @State private var connectionNotice: DJConnection.Notice?
  @State private var opening = false
  @State private var question: DJResearchBudget.Question?
  @State private var issue: String?
  @State private var model = ""
  @State private var source = ""
  @State private var indexing = false
  @State private var hasMusic = false
  private var colors: RadioPalette { RadioPalette(scheme: scheme) }

  private func settings(_ pane: SettingsPane? = nil) {
    prompt.cancel()
    windows.openSettings(station, pane: pane)
  }

  @AppStorage private var sideBySide: Bool
  @State private var overlay = false
  @State private var review = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(station: Station, windows: RadioWindows) {
    self.station = station
    self.windows = windows
    _sideBySide = AppStorage(wrappedValue: true, "showDJActivity", store: station.defaults)
  }

  var body: some View {
    GeometryReader { box in
      let inline = box.size.width >= StationLayout.minimumWidth + 300
      let visible = inline ? sideBySide : overlay
      VStack(spacing: 0) {
        header(showing: visible, width: box.size.width) {
          withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            if inline { sideBySide.toggle() } else { overlay.toggle() }
          }
        }
        HStack(spacing: 0) {
          conversation {
            if inline { sideBySide = true } else { overlay = true }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .disabled(!inline && visible)
          .accessibilityHidden(!inline && visible)
          if inline && visible {
            panel.frame(width: min(380, max(300, box.size.width * 0.36)))
              .transition(.move(edge: .trailing))
          }
        }
        .overlay(alignment: .trailing) {
          if !inline && visible {
            Color.black.opacity(0.15).onTapGesture { overlay = false }
            panel.frame(width: min(350, box.size.width - 50))
              .transition(.move(edge: .trailing)).shadow(color: .black.opacity(0.12), radius: 10)
          }
        }
        .clipped()
        NowPlayingBar(station: station)
      }
      .onChange(of: inline) { _, _ in overlay = false }
    }
    .frame(minWidth: StationLayout.minimumWidth, minHeight: 470)
    .background(colors.station).tint(colors.accent)
    .onReceive(station.$lines.removeDuplicates()) { lines = $0 }
    .onReceive(station.$chatRevision.dropFirst()) { _ in
      prompt.edit("")
      overlay = false
    }
    .onReceive(station.researchBudget.$question.removeDuplicates()) { question = $0 }
    .onReceive(station.$working.removeDuplicates()) { working = $0 }
    .onReceive(station.work.$opening.map { $0 != nil }.removeDuplicates()) { opening = $0 }
    .onReceive(station.$issue.removeDuplicates()) { issue = $0 }
    .onReceive(station.connection.$notice.removeDuplicates()) { connectionNotice = $0 }
    .onReceive(station.$model.removeDuplicates()) { model = $0 }
    .onReceive(station.$indexing.removeDuplicates()) { indexing = $0 }
    .onReceive(station.$libraryStatus.removeDuplicates()) { source = $0 }
    .onReceive(station.$catalog.map { !$0.songs.isEmpty }.removeDuplicates()) { hasMusic = $0 }
    .onChange(of: question?.id) { _, id in if id != nil { overlay = false } }
    .onDisappear { prompt.cancel() }
  }

  private var panel: some View {
    DJActivityPanel(work: station.work, budget: station.researchBudget, spending: station.spending, station: station) {
      overlay = false
      review += 1
    } showLog: {
      windows.openConversation(station.conversations, tab: .playback)
    } showRecordings: {
      windows.openRecordings(station)
    }
  }

  private func header(showing: Bool, width: CGFloat, toggle: @escaping () -> Void) -> some View {
    HStack(spacing: 8) {
      RadioMark().frame(width: 32, height: 32).accessibilityLabel(RadioIdentity.title)
      if width >= 540 {
        Text(RadioIdentity.title).font(.system(size: 19, weight: .black, design: .rounded)).italic().tracking(-0.7)
          .lineLimit(1).foregroundStyle(Color.primary).accessibilityHidden(true)
      }
      Button { RadioWindows.confirmNewChat(station) } label: {
        Image(systemName: "square.and.pencil").font(.system(size: 16, weight: .medium))
          .frame(width: 30, height: 30)
      }.radioHover().accessibilityLabel("New chat").help("New chat and clear queue (⌘N)")
      Spacer(minLength: 4)
      ResearchStatus(budget: station.researchBudget, spending: station.spending,
                     stop: station.stopResearch, resume: station.resumeResearch) { settings(.model) }
      Button { settings(.model) } label: {
        HStack(spacing: 5) {
          Text(model.nonempty ?? "Choose model").lineLimit(1).truncationMode(.middle)
          Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }.font(.system(size: 12, weight: .medium)).padding(.horizontal, 9).frame(height: 30)
      }.radioHover().layoutPriority(-1).help(model.isEmpty ? "Choose AI model" : "Change AI model · " + model)
      Button(action: toggle) {
        Image(systemName: "sidebar.right").font(.system(size: 16, weight: .medium))
          .foregroundStyle(showing ? colors.accent : Color.secondary)
          .frame(width: 30, height: 30)
          .background(colors.accent.opacity(showing ? 0.09 : 0), in: .rect(cornerRadius: 8))
      }.radioHover().accessibilityLabel(showing ? "Hide activity" : "Show activity")
        .help(showing ? "Hide DJ activity" : "Show DJ activity").keyboardShortcut("i", modifiers: [.command, .option])
      Button { settings() } label: {
        Image(systemName: "gearshape").font(.system(size: 16)).frame(width: 30, height: 30)
      }.radioHover().accessibilityLabel("Settings").help("Settings")
    }.buttonStyle(.plain).foregroundStyle(.secondary)
      .padding(.horizontal, 18).padding(.vertical, 10)
  }

  private func conversation(showActivity: @escaping () -> Void) -> some View {
    VStack(spacing: 0) {
      if lines.isEmpty && !working && question == nil {
        VStack(spacing: 13) {
          Text("What should we play?").font(.system(size: 29, weight: .medium)).tracking(-0.75)
          if hasMusic {
            Text("Name a track, set the mood or tell the DJ how to mix.")
              .foregroundStyle(.secondary).font(.system(size: 14))
          }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        StationThread(lines: lines, working: working && !opening && connectionNotice == nil, log: station.conversations.playback,
                      mixPreferences: station.mixPreferences, question: question, review: review, answer: station.answerResearch) {
          showActivity()
        }
      }
      VStack(spacing: 10) {
        if !hasMusic {
          HStack {
            if indexing { ProgressView().controlSize(.small) }
            Text(source).foregroundStyle(.secondary).lineLimit(2)
            if !indexing { Button("Choose music…") { settings(.library) }.buttonStyle(.link) }
          }.font(.callout)
        }
        if let issue {
          HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            Text(issue).lineLimit(4).textSelection(.enabled).help(issue)
            Spacer(minLength: 0)
            Button("Settings") { settings() }.buttonStyle(.link)
            Button { station.issue = nil } label: { Image(systemName: "xmark") }
              .buttonStyle(.plain).accessibilityLabel("Dismiss error")
          }.font(.callout).padding(.horizontal, 5)
        }
        if let notice = connectionNotice {
          HStack(spacing: 10) {
            Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange)
            Text(notice.text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            switch notice {
            case .interrupted:
              Button("Reconnect", action: station.reconnectDJ)
            case .saved:
              Button("Retry request", action: station.reconnectDJ).disabled(!hasMusic || working)
              Button(action: station.dismissRetry) { Image(systemName: "xmark") }
                .buttonStyle(.plain).accessibilityLabel("Dismiss retry")
            }
          }.font(.callout).controlSize(.small).padding(.horizontal, 5)
        } else if working && opening && question == nil {
          PlanningStatus(work:station.work,clock:station.openingClock,show:showActivity)
        }
        OpeningPermission(clock: station.openingClock)
        ChatComposer(prompt: prompt, working: working && question == nil, asking: question != nil, send: station.send, stop: station.stopDJ)
      }.frame(maxWidth: StationLayout.column).padding(.horizontal, StationLayout.margin)
        .padding(.top, 8).padding(.bottom, 16)
    }
  }
}

private struct StationThread: View {
  let lines: [ChatLine]
  let working: Bool
  let log: DirectorLog
  @ObservedObject var mixPreferences: MixPreferences
  let question: DJResearchBudget.Question?
  let review: Int
  let answer: (UUID, Int?) -> Void
  let activity: () -> Void
  private struct ScrollPosition: Equatable {
    let viewport: CGSize
    let distance: CGFloat
  }
  @Environment(\.colorScheme) private var scheme
  @State private var viewport: CGSize?
  @State private var atBottom = true
  @State private var scrolledBack = false

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 21) {
          ForEach(lines) { line in
            ChatMessage(line: line)
          }
          if let suggestion = mixPreferences.suggestion {
            VStack(alignment: .leading, spacing: 8) {
              Label("Proposed mix style for all models", systemImage: "slider.horizontal.3").font(.callout.weight(.medium))
              Text(verbatim: suggestion).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
              HStack(spacing: 16) {
                Button("Save for future sets", action: mixPreferences.saveSuggestion).buttonStyle(.borderedProminent)
                Button("Just this set", action: mixPreferences.dismiss).buttonStyle(.plain)
              }
            }.font(.callout).padding(14).frame(maxWidth: .infinity, alignment: .leading)
              .background(RadioPalette(scheme: scheme).accent.opacity(0.055), in: .rect(cornerRadius: 14))
          }
          if let question {
            ResearchPermission(question: question, answer: answer).id(question.id)
          } else if working {
            DJActivity(log: log, show: activity)
          }
          Color.clear.frame(height: 1).id("latest")
        }
        .frame(maxWidth: StationLayout.column, alignment: .leading)
        .padding(.horizontal, StationLayout.margin).padding(.top, 18)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: ScrollPosition.self) { geometry in
          let size = geometry.bounds(of: .scrollView)?.size ?? geometry.size
          return ScrollPosition(viewport: size, distance: geometry.frame(in: .scrollView).maxY - size.height)
        } action: { position in
          // Follow the last message through reflow, but leave a reader who
          // scrolled up in place. Evaluate the old position before updating it.
          if viewport != position.viewport {
            viewport = position.viewport
            if atBottom && position.distance > 0 {
              proxy.scrollTo("latest", anchor: .bottom)
              return
            }
          }
          atBottom = position.distance < 70
          scrolledBack = position.distance > 160
        }
      }
      .overlay(alignment: .top) {
        let surface = RadioPalette(scheme: scheme).station
        LinearGradient(colors: [surface, surface.opacity(0)], startPoint: .top, endPoint: .bottom)
          .frame(height: 12).allowsHitTesting(false)
      }
      .overlay(alignment: .bottom) {
        if scrolledBack {
          Button { proxy.scrollTo("latest", anchor: .bottom) } label: {
            Image(systemName: "arrow.down").frame(width: 30, height: 30).background(.regularMaterial, in: Circle())
              .overlay(Circle().stroke(.secondary.opacity(0.22)))
          }.accessibilityLabel("Latest message").buttonStyle(.plain).padding(.bottom, 6)
        }
      }
      .onChange(of: lines.last?.id, initial: true) { old, _ in
        if old == nil || atBottom || lines.last?.listener == true {
          proxy.scrollTo("latest", anchor: .bottom)
        }
      }
      .onChange(of: review) { _, _ in proxy.scrollTo("latest", anchor: .bottom) }
      .onChange(of: mixPreferences.suggestion) { _, text in
        if text != nil && atBottom { proxy.scrollTo("latest", anchor: .bottom) }
      }
      .onChange(of: question) { _, prompt in
        if prompt != nil { proxy.scrollTo("latest", anchor: .bottom) }
      }
      .onChange(of: working) { _, active in
        if active && atBottom { proxy.scrollTo("latest", anchor: .bottom) }
      }
    }
  }
}

private struct ChatMessage: View {
  let line: ChatLine
  @Environment(\.colorScheme) private var scheme
  private var message: AttributedString {
    (try? AttributedString(markdown: line.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
      ?? AttributedString(line.text)
  }
  var body: some View {
    Group {
      if line.listener {
        Text(verbatim: line.text).padding(.vertical, 10).padding(.horizontal, 15)
          .background(RadioPalette(scheme: scheme).accent.opacity(scheme == .light ? 0.075 : 0.105),
                      in: RoundedRectangle(cornerRadius: 19, style: .continuous))
          .padding(.leading, 56).frame(maxWidth: .infinity, alignment: .trailing)
      } else {
        VStack(alignment: .leading, spacing: 10) {
          if !line.text.isEmpty { Text(message).fixedSize(horizontal: false, vertical: true) }
          if let pdf = line.notebookPDF, pdf.isFileURL, pdf.pathExtension == "pdf" {
            HStack {
              Button { NSWorkspace.shared.open(pdf) } label: { Label("Open set notes", systemImage: "doc.richtext") }
              Button { NSWorkspace.shared.activateFileViewerSelecting([pdf]) } label: {
                Label("Show in Finder", systemImage: "folder")
              }
            }.controlSize(.small)
          }
          if !line.sources.isEmpty || line.beatportTrack != nil {
            HStack(spacing: 12) {
              if let url = line.beatportTrack { Link("Open on Beatport ↗", destination: url) }
              if !line.sources.isEmpty {
                Menu("Sources") {
                  ForEach(line.sources, id: \.self) { url in
                    Link((url.host ?? "Source") + url.path, destination: url)
                  }
                }.menuStyle(.borderlessButton).fixedSize()
              }
            }.font(.caption)
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
    }.font(.system(size: 15)).lineSpacing(4).textSelection(.enabled)
      .environment(\.openURL, OpenURLAction { url in
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") ? .systemAction : .discarded
      })
  }
}

private struct DJActivity: View {
  @ObservedObject var log: DirectorLog
  let show: () -> Void
  var body: some View {
    Button(action: show) {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        VStack(alignment:.leading,spacing:3) {
          Text(log.latestAction ?? (log.replies == 0 ? "Waiting for the DJ" : "Planning the set"))
            .fontWeight(.medium).lineLimit(1)
          TimelineView(.periodic(from:.now,by:1)) { clock in
            let elapsed = max(0,Int(clock.date.timeIntervalSince(log.lastResponse)))
            let time = String(format:"%d:%02d",elapsed/60,elapsed%60)
            let count = log.replies == 1 ? "1 model response" : "\(log.replies) model responses"
            Text(log.replies == 0 ? "\(time) elapsed" : "\(count) · \(time) since last response")
              .font(.caption).monospacedDigit()
          }
        }
        Image(systemName: "chevron.right").font(.caption2)
      }.foregroundStyle(.secondary)
    }.buttonStyle(.plain).help("Show DJ activity")
  }
}

private struct ChatComposer: View {
  @ObservedObject var prompt: PromptDictation
  let working: Bool
  let asking: Bool
  let send: (String) -> Void
  let stop: () -> Void
  @Environment(\.colorScheme) private var scheme
  @FocusState private var focused: Bool
  private var empty: Bool { prompt.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  private var recording: Bool { prompt.phase != .idle }

  private func submit() {
    guard !recording, !empty else { return }
    send(prompt.draft)
    prompt.edit("")
    focused = true
  }

  var body: some View {
    let accent = RadioPalette(scheme: scheme).accent
    let placeholder = recording ? "Listening…" : asking ? "Reply with a number or a message" : "Message your DJ"
    VStack(alignment: .leading, spacing: 7) {
      if let message = prompt.message {
        Text(message).foregroundStyle(.secondary).font(.callout).padding(.horizontal, 14)
      }
      HStack(alignment: .bottom, spacing: 9) {
        TextField(placeholder, text: Binding(get: { prompt.draft }, set: prompt.edit),
                  prompt: Text(""), axis: .vertical)
          .font(.system(size: 15)).textFieldStyle(.plain).lineLimit(1...6)
          .fixedSize(horizontal: false, vertical: true)
          .focused($focused).disabled(recording).onSubmit(submit)
          .onKeyPress(.return, phases: .down) { press in
            if press.modifiers.contains(.shift) { return .ignored }
            submit()
            return .handled
          }
          .overlay(alignment: .leading) {
            if prompt.draft.isEmpty {
              Text(placeholder).font(.system(size: 15)).foregroundStyle(.secondary).lineLimit(1)
                .allowsHitTesting(false).accessibilityHidden(true)
            }
          }
          .padding(.leading, 10).padding(.vertical, 8)
        if recording {
          if prompt.phase == .listening {
            Image(systemName: "waveform").foregroundStyle(RadioBrand.pink)
              .symbolEffect(.variableColor.iterative, isActive: true)
              .accessibilityLabel("Listening")
          } else { ProgressView().controlSize(.small) }
          Button { prompt.discard() } label: {
            Image(systemName: "xmark").frame(width: 27, height: 34)
          }.radioHover(radius: 14).help("Discard dictation").accessibilityLabel("Discard dictation")
          action("checkmark", label: "Finish dictation", disabled: prompt.phase != .listening) { prompt.toggle() }
        } else {
          Button { prompt.toggle() } label: {
            Image(systemName: "mic").font(.system(size: 18)).frame(width: 30, height: 34)
          }.radioHover(radius: 15).help("Dictate a message").accessibilityLabel("Dictate a message")
          if working && empty {
            action("stop.fill", label: "Stop DJ work and automatic refills") { stop() }
          } else {
            action("arrow.up", label: working ? "Send feedback (use /now to interrupt)" : "Send", disabled: empty, perform: submit)
          }
        }
      }.buttonStyle(.plain).padding(10)
        .background {
          RoundedRectangle(cornerRadius: 25, style: .circular)
            .fill(scheme == .light ? Color.white : Color(white: 0.16))
            .shadow(color: .black.opacity(0.06), radius: 5, y: 2)
        }
        .overlay(RoundedRectangle(cornerRadius: 25, style: .circular)
          .strokeBorder(recording ? RadioBrand.pink : focused ? accent.opacity(0.48) : Color.primary.opacity(0.17)))
    }
    .onAppear { focused = true }
    .onChange(of: prompt.phase) { _, phase in if phase == .idle { focused = true } }
    .onExitCommand { if recording { prompt.discard() } }
  }

  private func action(_ symbol: String, label: String, disabled: Bool = false,
                      perform: @escaping () -> Void) -> some View {
    Button(action: perform) {
      Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
        .foregroundStyle(scheme == .light ? .white : .black)
        .frame(width: 34, height: 34).background(Color.primary.opacity(disabled ? 0.24 : 1), in: Circle())
    }.accessibilityLabel(label).help(label).disabled(disabled)
  }
}
