import SwiftUI

struct ResearchPermission: View {
  let question: DJResearchBudget.Question
  let answer: (UUID, Int?) -> Void
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label {
        Text(question.renewing ? "Allow more background research?" : "Allow background research?")
      } icon: {
        Image(systemName: "magnifyingglass").foregroundStyle(RadioPalette(scheme: scheme).accent)
      }
        .font(.system(size: 14, weight: .semibold))
      Text(verbatim: question.purpose).font(.system(size: 14))
        .lineSpacing(2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
      VStack(alignment: .leading, spacing: 4) {
        if let estimate = question.estimate(question.suggested) {
          Text("About \(estimate) based on recent requests. Actual costs can vary. Web fees are extra.")
        }
        Text("The DJ can keep researching across tracks until these requests run out. Chat and refills are separate.")
        if let hint = question.hint { Text(hint).foregroundStyle(.primary) }
      }.font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 12) {
        Button {
          answer(question.id, question.suggested)
        } label: {
          Text(question.suggested == 1 ? "Allow 1 request" : "Allow \(question.suggested) requests")
            .fontWeight(.medium)
            .foregroundStyle(scheme == .light ? Color.white : Color.black)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(RadioPalette(scheme: scheme).accent, in: Capsule())
        }.buttonStyle(.plain)
        Button("No thanks") { answer(question.id, nil) }.buttonStyle(.plain)
      }.controlSize(.regular)
      Text(question.averageUSD == nil
           ? "To change the limit, reply with a count such as “10 requests”."
           : "Or reply with a count such as “10 requests”. A dollar amount gives an estimate for you to confirm.")
        .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
      .background(RadioPalette(scheme: scheme).accent.opacity(0.055), in: .rect(cornerRadius: 16))
      .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(RadioPalette(scheme: scheme).accent.opacity(0.17)))
  }
}

struct ResearchStatus: View {
  @ObservedObject var budget: DJResearchBudget
  @ObservedObject var spending: DJSpending
  let stop: () -> Void
  let resume: () -> Void
  let settings: () -> Void
  var body: some View {
    if spending.metered {
      Menu {
        Text(spending.status)
        if let renewal = spending.renewal { Text(renewal) }
        Button("Change DJ budget…", action: settings)
        if spending.policy != .local {
          Button(budget.disabled ? "Resume research" : "Stop research", action: budget.disabled ? resume : stop)
        }
      } label: {
        Text(spending.policy == .local ? "Local" : spending.mayStart
             ? DJSpending.usd(spending.available) + " left" : "DJ paused")
          .font(.system(size: 12)).monospacedDigit()
      }.menuStyle(.borderlessButton).fixedSize().help(spending.status)
    } else if budget.disabled || budget.remaining > 0 || budget.used > 0 {
      Menu {
        if budget.disabled {
          Button("Let the DJ ask again", action: resume)
        } else {
          Text("Background research")
          Text(budget.used == 1 ? "1 request used this session" : "\(budget.used) requests used this session")
          Text("\(budget.remaining) remaining")
          Divider()
          Button("Stop research and clear allowance", action: stop)
        }
      } label: {
        Label(budget.disabled ? "Research off" : "Research · \(budget.remaining.formatted(.number.notation(.compactName))) left",
              systemImage: "magnifyingglass")
          .font(.system(size: 12)).monospacedDigit().labelStyle(.titleAndIcon)
      }.menuStyle(.borderlessButton).fixedSize()
        .help(budget.disabled ? "Background research is off" : "Background research · \(budget.remaining) requests left")
    }
  }
}
