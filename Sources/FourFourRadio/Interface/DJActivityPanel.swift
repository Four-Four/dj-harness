import SwiftUI

struct DJActivityPanel: View {
  @ObservedObject var work: DJWorkLog
  @ObservedObject var budget: DJResearchBudget
  @ObservedObject var spending: DJSpending
  let station: Station
  let showChat: () -> Void
  let showLog: () -> Void
  let showRecordings: () -> Void
  @Environment(\.colorScheme) private var scheme
  @State private var plan = ""
  @State private var fullPlan = false
  @State private var playing = false
  @State private var preparedBars = 0
  @State private var queued = 0
  @State private var count = 10
  private var palette: RadioPalette { RadioPalette(scheme: scheme) }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("Activity").font(.system(size: 17, weight: .semibold))
        Spacer()
        Button(action: showLog) {
          Label("Full log", systemImage: "arrow.up.right.square")
            .font(.system(size: 12, weight: .medium))
        }.buttonStyle(.plain).foregroundStyle(palette.accent).help("Open detailed DJ activity")
      }.padding(.horizontal, 17).padding(.top, 15)
      research.padding(.horizontal, 17).padding(.vertical, 13)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          if work.usage.replies > 0 { DJUsageBreakdown(usage:work.usage) }
          if playing && station.mixPoints {
            Label("\(preparedBars) bars arranged · \(queued) tracks queued",systemImage:"music.note.list")
              .monospacedDigit().foregroundStyle(.secondary)
              .help("Remaining bars in linked deck arrangements. Free play between them is excluded.")
          }
          if playing || !station.recentComparisons.isEmpty { MasterCheckView(station:station) }
          Button(action:showRecordings) {
            Label("Recordings",systemImage:"waveform").fontWeight(.semibold)
          }.buttonStyle(.plain).foregroundStyle(palette.accent).help("Browse recordings and review a set")
          ReviewControls(queue: station.reviews, station: station,
                         enabled: spending.policy != .local && !budget.disabled, accent: palette.accent)
          if !plan.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
              Button { fullPlan.toggle() } label: {
                HStack {
                  Label("Set plan", systemImage: "list.bullet.indent").fontWeight(.semibold)
                  Spacer()
                  Image(systemName: fullPlan ? "chevron.up" : "chevron.down").font(.caption)
                }.contentShape(Rectangle())
              }.buttonStyle(.plain).foregroundStyle(palette.accent)
              Text(verbatim: plan).lineSpacing(3).lineLimit(fullPlan ? nil : 4)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }.padding(12).background(palette.inset, in: .rect(cornerRadius: 12))
          }
          if let latest = work.receipts.last {
            DisclosureGroup {
              ForEach(Array(work.receipts.dropLast().reversed().enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                  .foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading)
                  .padding(.vertical, 3)
              }
            } label: {
              VStack(alignment:.leading,spacing:5) {
                Label("Playback",systemImage:"waveform").fontWeight(.semibold)
                Text(verbatim:latest).lineLimit(4).foregroundStyle(.secondary)
              }
            }.textSelection(.enabled)
          }
          if let current = work.current {
            DJWorkRow(item: current, running: true)
          }
          if !work.history.isEmpty {
            Text("Recent work").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            ForEach(work.history.prefix(count)) { item in
              DJWorkRow(item: item, running: false)
              Divider()
            }
            if work.history.count > count {
              Button("Show earlier work") { count += 10 }.buttonStyle(.plain).foregroundStyle(palette.accent)
            }
          }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(17)
      }
    }
    .font(.system(size: 13))
    .background(scheme == .light ? Color(red: 0.963, green: 0.971, blue: 0.977) : Color(white: 0.13))
    .overlay(alignment: .leading) { Divider() }
    .onReceive(station.$setPlan.removeDuplicates()) { plan = $0 }
    .onReceive(station.$audio.map(\.playing).removeDuplicates()) { playing = $0 }
    .onReceive(station.$audio.map { Int(ceil($0.coverage.bars)) }.removeDuplicates()) { preparedBars = $0 }
    .onReceive(station.$audio.map { $0.upcoming.count }.removeDuplicates()) { queued = $0 }
  }

  private var research: some View {
    VStack(alignment: .leading, spacing: 6) {
      if spending.metered {
        Text(spending.status).fontWeight(.medium).monospacedDigit()
        if let renewal = spending.renewal { Text(renewal).foregroundStyle(.secondary) }
      }
      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass").foregroundStyle(palette.accent)
        Text("Research").fontWeight(.semibold)
        Spacer()
        if budget.disabled || work.failed || work.caughtUp {
          Button(budget.disabled && !spending.metered ? "Ask again" : "Resume") { station.resumeResearch() }
            .buttonStyle(.plain).foregroundStyle(palette.accent)
        } else if budget.question != nil {
          Button("Review in chat", action: showChat).buttonStyle(.plain).foregroundStyle(palette.accent)
        } else if (spending.metered && spending.mayStart) || budget.remaining > 0 || work.current?.kind == .research {
          Button("Stop") { station.stopResearch() }.buttonStyle(.plain).foregroundStyle(palette.accent)
            .help("Stop background research and clear its remaining allowance")
        }
      }
      Group {
        if !spending.mayStart { Text("Using local music connections") }
        else if budget.disabled { Text("Off for this session") }
        else if work.failed { Text("Paused after a request failed") }
        else if budget.question != nil { Text("Waiting for your permission") }
        else if !playing { Text("Waiting for playback") }
        else if work.caughtUp { Text("Up to date · waiting for a new track") }
        else if work.current?.kind == .research { Text("Researching now") }
        else if let date = work.nextDate, date > Date() {
          Text("Next check around ") + Text(date, style: .time)
        } else if spending.metered && work.nextDate == nil { Text("No visit scheduled") }
        else { Text("Waiting for the queue to be ready") }
      }.foregroundStyle(.secondary)
      if budget.used > 0 || budget.remaining > 0 {
        Text(budget.used == 1 ? "1 request used · \(budget.remaining) left" : "\(budget.used) requests used · \(budget.remaining) left")
          .monospacedDigit().foregroundStyle(palette.accent)
      }
      if let next = work.nextPurpose, budget.remaining > 0 || spending.metered, next != DJTurn.FollowUp.ongoing.purpose {
        Text(verbatim: next).lineLimit(3).help(next)
      }
    }.font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct DJWorkRow: View {
  let item: DJWork
  let running: Bool
  @Environment(\.colorScheme) private var scheme
  @State private var expanded = false
  private var accent: Color { RadioPalette(scheme: scheme).accent }
  private var icon: String {
    switch item.kind {
    case .research: "magnifyingglass"
    case .review: "music.note.list"
    case .listener: "bubble.left"
    case .refill: "music.note.list"
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      Button { expanded.toggle() } label: {
        HStack(spacing: 7) {
          if running { ProgressView().controlSize(.mini) }
          else { Image(systemName: icon).foregroundStyle(accent) }
          Text(item.kind.rawValue).fontWeight(.semibold)
          Spacer(minLength: 2)
          Text(item.started, format: .dateTime.hour().minute()).font(.caption).foregroundStyle(.secondary)
            .help(item.started.formatted(date: .abbreviated, time: .standard))
          Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2).foregroundStyle(.secondary)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain)
      if let outcome = item.outcome { Text(outcome).foregroundStyle(.secondary) }
      if expanded || (item.update.isEmpty && item.tracks.isEmpty && item.receipts.isEmpty) {
        Text(verbatim: item.purpose).foregroundStyle(.secondary).lineLimit(expanded ? nil : 2)
      }
      if !item.update.isEmpty {
        Text(verbatim: item.update).lineSpacing(3).lineLimit(expanded ? nil : 5).textSelection(.enabled)
      }
      if !item.tracks.isEmpty {
        Text(item.tracks.joined(separator: "  →  ")).font(.system(size: 12, weight: .medium))
          .lineLimit(expanded ? nil : 3).foregroundStyle(accent).textSelection(.enabled)
      }
      if expanded, let plan = item.plan {
        Text("Set plan").font(.callout.bold())
        Text(verbatim: plan).foregroundStyle(.secondary).textSelection(.enabled)
      }
      if expanded, let seconds = item.apiSeconds, seconds > 0 {
        Text("Waiting for model · \(seconds.formatted(.number.precision(.fractionLength(1))))s total")
          .font(.caption).foregroundStyle(.secondary)
        if let sizes = item.toolBytes, !sizes.isEmpty {
          let tools = sizes.sorted { $0.value > $1.value }.prefix(3)
          Text(tools.map { $0.key + " " + $0.value.formatted(.byteCount(style:.file)) }.joined(separator:" · "))
            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
      }
      if expanded, let reports = item.clipReports, !reports.isEmpty {
        Text("Listening").font(.callout.bold())
        ForEach(reports.indices, id: \.self) { i in
          Text(verbatim: reports[i]).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
      }
      if expanded || running || (item.update.isEmpty && item.tracks.isEmpty && item.receipts.isEmpty) {
        let steps = expanded ? item.steps : Array(item.steps.suffix(1))
        ForEach(steps.indices, id: \.self) { i in
          Text(verbatim: steps[i]).font(.callout).foregroundStyle(.secondary).lineLimit(expanded ? nil : 2)
        }
      }
      if !item.receipts.isEmpty {
        Label(item.receipts.joined(separator: "\n"), systemImage: "checkmark.circle")
          .font(.callout).foregroundStyle(accent).lineLimit(expanded ? nil : 3)
      }
      if !item.openingMetrics.isEmpty {
        Text(item.openingMetrics).font(.caption).monospacedDigit().foregroundStyle(.secondary)
          .help("Time from the request to the first audio buffer the device reported playing and to the DJ’s completed plan.")
      }
      if !item.metrics.isEmpty {
        Text(item.metrics).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
          .help(item.usageHelp)
      }
    }.fixedSize(horizontal: false, vertical: true)
  }
}

private struct ReviewControls: View {
  @ObservedObject var queue: SetReviewQueue
  let station: Station
  let enabled: Bool
  let accent: Color

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label("Set reviews", systemImage: "clock.arrow.circlepath").fontWeight(.semibold)
        Spacer()
        if queue.active {
          Button("Pause") { queue.stop(station) }.buttonStyle(.plain).foregroundStyle(accent)
        } else {
          Button("Review past sets") { queue.startHistory(station) }
            .buttonStyle(.plain).foregroundStyle(accent).disabled(!enabled || queue.pending == 0)
        }
      }
      Toggle("Review new mixes automatically", isOn: $queue.automatic)
        .toggleStyle(.switch).controlSize(.small)
        .onChange(of: queue.automatic) { _, on in if !on && queue.reviewingRecent { queue.stop(station) } }
      Group {
        if queue.pending > 0 {
          Text("\(queue.pending) pending · \(queue.batches) \(queue.batches == 1 ? "request" : "requests") to review all")
        } else if queue.status.isEmpty { Text("No transitions with new listening evidence") }
        if !enabled { Text("Enable model research to review sets.") }
        else if !queue.status.isEmpty { Text(verbatim: queue.status) }
      }.foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
    }.help("Uses your research budget. Reviews up to eight transitions per request using saved notes and deck cues. No audio is uploaded.")
  }
}
