import SwiftUI

struct DJUsageBreakdown: View {
  let usage: DJWorkLog.Usage
  private var known: Bool { usage.replies > usage.unpriced }

  var body: some View {
    DisclosureGroup {
      VStack(alignment:.leading,spacing:6) {
        Text("Since \(usage.started.formatted(date:.abbreviated,time:.shortened))")
        Text("\(usage.replies) replies · \(usage.clips)s audio")
        if let meter = usage.playback, meter.frames > 0 {
          LabeledContent("Music played",value:radioTime(meter.seconds))
          if let hourly = meter.hourly {
            LabeledContent("Est. per hour played",value:DJSpending.usd(hourly))
              .help("Includes planning and research since playback tracking started in this chat. The spending limit uses elapsed clock time.")
          } else if meter.unpriced == 0 && meter.replies > 0 {
            Text("Hourly estimate appears after one minute of music.")
          }
        }
        if usage.input > 0 {
          let hit = Double(usage.cached) / Double(usage.input)
          Text("\(usage.input.formatted()) input tokens · \(hit.formatted(.percent.precision(.fractionLength(0)))) reused")
          Text("\(usage.written.formatted()) tokens written to cache")
        }
        if known {
          Divider()
          LabeledContent("Cache reads",value:DJSpending.usd(usage.readUSD))
          LabeledContent("Cache writes",value:DJSpending.usd(usage.writeUSD))
          LabeledContent("Model output",value:DJSpending.usd(usage.outputUSD))
          let other = max(0,usage.estimate-usage.readUSD-usage.writeUSD-usage.outputUSD)
          LabeledContent("Other input & search",value:DJSpending.usd(other))
        }
        if usage.unpriced > 0 { Text("No price for \(usage.unpriced) of \(usage.replies) replies.") }
        if usage.results > 0 {
          Divider()
          Text("Tool results · \(usage.results.formatted(.byteCount(style:.file)))")
          if usage.shortened > 0 {
            Text("Compaction removed \(usage.shortened.formatted(.byteCount(style:.file))) of tool text.")
          }
        }
        if known { Text("Estimates can omit search fees. New Chat keeps the hourly limit in effect.") }
      }.font(.callout).monospacedDigit().foregroundStyle(.secondary)
        .frame(maxWidth:.infinity,alignment:.leading).padding(.top,6)
    } label: {
      HStack {
        Text("Chat usage").fontWeight(.semibold)
        Spacer()
        if known { Text("≈ " + DJSpending.usd(usage.estimate)).monospacedDigit() }
      }
    }
  }
}

struct MasterCheckView: View {
  let station: Station
  @State private var open = false
  var body: some View {
    DisclosureGroup("Master signal",isExpanded:$open) {
      if open {
        TimelineView(.periodic(from:.now,by:2)) { _ in
          VStack(alignment:.leading,spacing:5) {
            if let reading = station.latestCheck {
              Text(String(format:"RMS %.1f dBFS · Bass %.1f dBFS",reading.level,reading.bass)).monospacedDigit()
              if let drift = reading.driftMS { Text("Pulse trend \(drift) ms in 4s") }
              if !reading.cues.isEmpty { Text(reading.cues.joined(separator:" · ")) }
              Text("Last 4s before local volume. These measurements flag passages to check by ear.")
            } else { Text("No recent measurement available.") }
            let comparisons = station.recentComparisons
            if !comparisons.isEmpty {
              Divider()
              Text("Rehearsal and playback").fontWeight(.semibold).foregroundStyle(.primary)
              ForEach(comparisons.indices.reversed(),id:\.self) { i in
                Text(verbatim:comparisons[i].text).monospacedDigit()
              }
              Text("A common timing offset measures the whole mix. It cannot tell which decks are in sync.")
            }
          }.font(.callout).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading).padding(.top,6)
        }
      }
    }
  }
}
