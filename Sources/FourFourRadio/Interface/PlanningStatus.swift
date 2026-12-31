import SwiftUI

/// Keep the second hand local to the status row. The chat, input and deck
/// display do not need to lay out again when the elapsed time changes.
struct PlanningStatus: View {
  @ObservedObject var work: DJWorkLog
  var clock: OpeningClock? = nil
  let show: () -> Void
  var body: some View {
    if let opening = work.opening {
      TimelineView(.periodic(from:opening.started,by:1)) { tick in
        PlanningRow(plan:opening,now:tick.date,show:show,limit:clock?.waiting == true && opening.selecting ? clock?.remaining : nil)
      }
    }
  }
}

struct PlanningRow: View {
  let plan: OpeningPlan
  let now: Date
  let show: () -> Void
  var limit: Int? = nil
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    let accent = RadioPalette(scheme:scheme).accent
    let estimate = limit.map { String(format:"Prep limit in %d:%02d",$0/60,$0%60) } ?? plan.estimate(at:now)
    let elapsed = plan.clock(at:now)
    let detail = plan.detail
    Button(action:show) {
      HStack(spacing:10) {
        ProgressView().controlSize(.small).tint(accent).frame(width:18)
        VStack(alignment:.leading,spacing:5) {
          HStack(spacing:6) {
            Text(plan.activity).font(.system(size:13,weight:.semibold))
            Spacer(minLength:0)
            Text(elapsed).monospacedDigit().foregroundStyle(accent)
              .font(.system(size:12,weight:.medium)).fixedSize()
          }
          HStack(spacing:6) {
            ViewThatFits(in:.horizontal) {
              Text(detail).fixedSize()
              if plan.candidates > 0 { Text(plan.candidates == 1 ? "1 track found" : "\(plan.candidates) tracks found").fixedSize() }
              Text(plan.replies == 0 ? "Awaiting reply" : plan.replies == 1 ? "1 reply" : "\(plan.replies) replies")
            }
            Spacer(minLength:0)
            if let estimate { Text(estimate).fixedSize().layoutPriority(1) }
          }
          .font(.system(size:11)).monospacedDigit().foregroundStyle(.secondary)
        }
        Image(systemName:"chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
      }
      .lineLimit(1).padding(.horizontal,12).padding(.vertical,10)
      .background(accent.opacity(scheme == .dark ? 0.12 : 0.055),in:.rect(cornerRadius:12))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel([plan.activity,detail,"Elapsed " + elapsed,estimate].compactMap { $0 }.joined(separator:". "))
    .accessibilityHint("Show DJ activity")
    .help("Show DJ activity. Estimated time uses recent starts with the same model and effort. \(detail)")
  }
}
