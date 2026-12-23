import AppKit
import SwiftUI

struct DirectorConversationView: View {
  @ObservedObject var conversations: DirectorConversations
  @Environment(\.colorScheme) private var scheme
  var body: some View {
    VStack(spacing: 0) {
      DirectorFeed(log: conversations.playback)
    }.background(RadioPalette(scheme: scheme).backdrop).tint(RadioPalette(scheme: scheme).accent)
  }
}

private struct DirectorFeed: View {
  @ObservedObject var log: DirectorLog
  @Environment(\.colorScheme) private var scheme
  @State private var following = true
  @State private var visibleCount = 30
  @State private var detail: DirectorMessage?
  private var colors: RadioPalette { RadioPalette(scheme: scheme) }

  var body: some View {
    VStack(spacing: 0) {
      if log.entries.isEmpty {
        ContentUnavailableView("No messages yet", systemImage: "text.bubble",
          description: Text("Send a message to see the DJ’s requests and results."))
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            // Accessibility scrolling through the lazy layout can trap inside
            // SwiftUI. Materialise a bounded page, including its scroll targets.
            VStack(alignment: .leading, spacing: 12) {
              if log.trimmed { Text("Earlier messages have been removed.").font(.caption).foregroundStyle(.secondary) }
              if log.entries.count > visibleCount {
                Button("Show earlier activity") {
                  following = false
                  visibleCount += 30
                }.buttonStyle(.link)
              }
              ForEach(log.entries.suffix(visibleCount)) { entry in
                let radio = entry.sender == RadioIdentity.title
                HStack(alignment: .top, spacing: 11) {
                  Image(systemName: radio ? "opticaldisc" : "waveform")
                    .foregroundStyle(radio ? Color.secondary : colors.accent)
                    .frame(width: 26, height: 26).background(colors.inset, in: Circle())
                  VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                      Text(entry.sender).fontWeight(.semibold).foregroundStyle(radio ? Color.primary : colors.accent)
                        .truncationMode(.middle).help(entry.sender)
                      Spacer(minLength: 0)
                      Text("Turn \(entry.turn) · " + entry.date.formatted(.dateTime.hour().minute().second()))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                    }.lineLimit(1)
                    Text(entry.title.replacingOccurrences(of: "_", with: " "))
                      .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                      .fixedSize(horizontal: false, vertical: true).help(entry.title)
                    Text(verbatim: entry.preview).lineSpacing(3)
                      .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if entry.details != nil {
                      Button("View details…") { detail = entry }.buttonStyle(.link).font(.caption)
                    }
                  }.padding(12).background(radio ? colors.inset : colors.accent.opacity(0.09),
                                           in: RoundedRectangle(cornerRadius: 12))
                }.id(entry.id)
              }
              Color.clear.frame(height: 4).id("latest")
            }.frame(maxWidth: StationLayout.column).padding(.horizontal, 16).padding(.top, 16)
              .frame(maxWidth: .infinity)
          }
          .onChange(of: following ? log.entries.last?.id : nil, initial: true) { _, id in
            if id != nil { proxy.scrollTo("latest", anchor: .bottom) }
          }
        }
      }
      Divider()
      HStack(spacing: 12) {
        if log.active { ProgressView().controlSize(.small) }
        Text(log.status).foregroundStyle(.secondary).lineLimit(2)
        Spacer()
        Toggle("Follow latest", isOn: $following).toggleStyle(.checkbox).fixedSize()
        Button {
          copyText(log.entries.map(\.summary).joined(separator: "\n\n"))
        } label: { Image(systemName: "doc.on.doc") }
          .buttonStyle(.borderless).disabled(log.entries.isEmpty)
          .accessibilityLabel("Copy conversation").help("Copy conversation previews")
      }.padding(.horizontal, 16).padding(.vertical, 12).background(colors.deck)
    }
    .sheet(item: $detail) { entry in
      DirectorDetail(entry: entry)
    }
  }
}

private func copyText(_ text: String) {
  NSPasteboard.general.clearContents()
  NSPasteboard.general.setString(text, forType: .string)
}

private struct DirectorDetail: View {
  let entry: DirectorMessage
  @Environment(\.dismiss) private var dismiss
  @State private var formatted: String?
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(entry.sender + " · " + entry.title).font(.headline)
      if let formatted { ReadOnlyMessage(text: formatted) }
      else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
      HStack {
        Button("Copy original") { copyText(entry.details ?? entry.preview) }
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }.padding(18).frame(minWidth: 420, idealWidth: 660, minHeight: 300, idealHeight: 480)
    .task {
      let text = entry.details ?? entry.preview
      let value = await Task.detached(priority: .userInitiated) {
        guard let data = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
              let pretty = try? JSONSerialization.data(withJSONObject: data,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return text }
        return String(decoding: pretty, as: UTF8.self)
      }.value
      if !Task.isCancelled { formatted = value }
    }
  }
}

// Native text storage keeps a full catalogue selectable without creating a
// SwiftUI view per record or laying it out on every progress change.
private struct ReadOnlyMessage: NSViewRepresentable {
  let text: String
  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSTextView.scrollableTextView()
    if let view = scroll.documentView as? NSTextView {
      view.isEditable = false
      view.isSelectable = true
      view.isRichText = false
      view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
      view.textContainerInset = NSSize(width: 10, height: 10)
      view.string = text
    }
    return scroll
  }
  func updateNSView(_ view: NSScrollView, context: Context) {}
}
