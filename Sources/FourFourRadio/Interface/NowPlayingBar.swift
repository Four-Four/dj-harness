import SwiftUI

struct NowPlayingBar: View {
  @ObservedObject var station: Station
  @Environment(\.colorScheme) private var scheme
  @State private var priorVolume = 0.8
  @AppStorage private var decksExpanded: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var head: Playhead { station.audio.head }
  private var next: Song? { head.incoming ?? station.audio.upcoming.first }
  private var palette: RadioPalette { RadioPalette(scheme: scheme) }

  init(station: Station) {
    self.station = station
    _decksExpanded = AppStorage(wrappedValue: false, "mixingDecksExpanded", store: station.defaults)
  }

  private func transition(_ song: Song, compact: Bool) -> String {
    let status = station.audio.mixPoints
    if case .bounded = status, let label = status.label(at: head.position) { return label }
    if song.handover != .automatic { return song.handover == .cut ? "Cut" : "Fade" }
    if station.mixPoints, let label = status.label(at: head.position, compact: compact) {
      if case let .ready(_, _, bars) = status { return "\(bars) bars · " + label }
      return label
    }
    return "Auto blend"
  }

  private func mixHelp(_ fallback: String) -> String {
    if let detail = head.layerDetail { return detail }
    guard head.mix.isEmpty, let plan = head.schedule else { return fallback }
    var text = [plan.status.help,plan.overlap.arrangement.rawValue.capitalized]
    if let loop = plan.overlap.loop { text.append("Third deck · " + String(loop.request.beats) + "-beat loop") }
    text += plan.overlap.fx.map(\.summary)
    if let report = plan.timing, let gap = report.predictedMS {
      let shift = report.appliedMS+report.advanceMS
      text.append(String(format:"Estimated attack gap %+.1f ms · cue advance %+.1f ms",gap,shift))
    } else if plan.overlap.matched { text.append("Attack timing uncertain") }
    return text.joined(separator:"\n")
  }

  var body: some View {
    VStack(spacing: 5) {
      // Insert the monitor above the controls so the seek target never moves.
      if decksExpanded {
        let display = head.displayedDecks
        DeckStrip(mix: display, live: display?.hasOutput(station.audio) == true)
          .transition(.opacity)
      }
      GeometryReader { box in
        // Give the space back to the titles gradually as the window narrows.
        let minimum = StationLayout.minimumWidth - 2 * StationLayout.margin
        let extra = min(1, max(0, (box.size.width - minimum) / 200))
        HStack(spacing: 8 + 6 * extra) {
          Thumbnail(song: head.song).frame(width: 50, height: 50)
          metadata.frame(maxWidth: .infinity, alignment: .leading)
          transport.fixedSize()
          Divider().frame(height: 20)
          HStack(spacing: 1) {
            Button {
              if station.volume == 0 { station.volume = priorVolume }
              else { priorVolume = station.volume; station.volume = 0 }
            } label: {
              Image(systemName: station.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 24, height: 30)
            }.radioHover(radius: 12).accessibilityLabel(station.volume == 0 ? "Unmute" : "Mute")
              .help(station.volume == 0 ? "Unmute" : "Mute")
            RadioSlider(value: station.volume, upper: 1) { station.volume = $0 }
              .frame(width: 64 + 36 * extra)
          }
        }.buttonStyle(.plain)
      }.frame(height: 50)
      RadioSlider(value: head.position, upper: head.song == nil ? 0 : head.duration, isPosition: true) {
        [id = head.song?.id] seconds in
        if let id { station.seek(seconds, trackID: id) }
      }.id(head.playID)
      GeometryReader { box in
        queue(compact: box.size.width < 570)
          .frame(maxHeight:.infinity)
      }.frame(height: 21)
    }
    .frame(maxWidth: StationLayout.column)
    .padding(.horizontal, StationLayout.margin).padding(.top, 14).padding(.bottom, 13)
    .frame(maxWidth: .infinity)
    .background(Color.primary.opacity(scheme == .light ? 0.025 : 0.035))
    .overlay(alignment: .top) { Divider() }
  }

  @ViewBuilder private var metadata: some View {
    if let song = head.song {
      VStack(alignment: .leading, spacing: 3) {
        RadioMarquee(title: song.title, trackID: song.id, size: 15, weight: .semibold)
          .frame(height: 20).help(song.title)
        HStack(spacing: 8) {
          if !song.artist.isEmpty {
            RadioMarquee(title: song.artist, trackID: song.id, size: 13, weight: .regular,
                         secondary: true, fitText: true)
              .frame(height: 18).help(song.artist)
          }
          if let bpm = head.bpm {
            Text(bpm.formatted(.number.precision(.fractionLength(1))) + " BPM")
              .font(.system(size: 10, weight: .semibold)).monospacedDigit()
              .foregroundStyle(palette.accent).fixedSize()
              .padding(.horizontal, 6).padding(.vertical, 3)
              .background(palette.accent.opacity(0.09), in: .rect(cornerRadius: 5))
          }
        }.padding(.trailing, 8)
      }
    } else {
      Text(station.audio.preparing ? "Loading music…" : "Nothing playing")
        .font(.system(size: 15, weight: .semibold)).lineLimit(1)
    }
  }

  private var transport: some View {
    HStack(spacing: 9) {
      Button(action: station.toggle) {
        Image(systemName: station.audio.playing ? "pause.fill" : "play.fill")
          .font(.system(size: 15, weight: .bold)).offset(x: station.audio.playing ? 0 : 1)
          .foregroundStyle(scheme == .light ? Color.white : Color.black)
          .frame(width: 36, height: 36).background(Color.primary, in: Circle())
      }
      .disabled(head.song == nil && station.audio.upcoming.isEmpty)
      .accessibilityLabel(station.audio.playing ? "Pause" : "Play")
      .help(station.audio.playing ? "Pause" : "Play")
      Button(action: station.skip) {
        Image(systemName: "forward.end.fill").font(.system(size: 15)).frame(width: 26, height: 34)
      }.radioHover(radius: 12).disabled(head.song == nil).accessibilityLabel("Next track").help("Next track")
    }
  }

  private func queue(compact: Bool) -> some View {
    HStack(spacing: compact ? 6 : 9) {
      RecordControl(recording:station.recording, playing:station.audio.playing, compact:compact)
      if !compact { Divider().frame(height: 12) }
      if let next {
        Text((head.mix.isEmpty && head.decks == nil) || (head.passage && head.incoming == nil) ? "NEXT" : "INTO")
          .font(.system(size: 10, weight: .bold)).tracking(0.65)
          .foregroundStyle(palette.accent).fixedSize()
        RadioMarquee(title: [next.title, next.artist].filter { !$0.isEmpty }.joined(separator: "  ·  "),
                     trackID: next.id, size: 12, weight: .medium, secondary: true)
          .frame(height: 17).help(next.title + " — " + next.artist)
        Divider().frame(height: 12)
        if head.decks == nil {
          let summary = head.layerSummary ?? head.mix.nonempty ?? transition(next, compact: compact)
          Text(summary)
            .font(.system(size: 11, weight: .medium)).monospacedDigit().fixedSize()
            .help(mixHelp(head.mix.isEmpty && next.handover == .automatic ? station.audio.mixPoints.help.nonempty ?? summary : summary))
        }
      } else {
        if head.decks == nil {
          Text(head.layerSummary ?? (head.song == nil ? station.libraryStatus : station.working ? "DJ active" : "Queue empty"))
            .help(head.layerDetail ?? "")
            .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer(minLength: 0)
      }
      if let mix = head.decks {
        if let change = mix.nextLead {
          Text((compact ? "D" : "Deck ") + "\(change.deck) leads in " + radioTime(ceil(change.seconds)))
            .font(.system(size:11,weight:.medium)).monospacedDigit().fixedSize()
        } else {
          Text("Mix ends in " + radioTime(ceil(mix.remaining)))
            .font(.system(size:11,weight:.medium)).monospacedDigit().fixedSize()
        }
      }
      deckButton
    }
  }

  private var deckButton: some View {
    let label = decksExpanded ? "Hide mixing decks" : "Show mixing decks"
    return Button {
      withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { decksExpanded.toggle() }
    } label: {
      HStack(spacing: 5) {
        if let mix = head.displayedDecks {
          Text(mix.count == 1 ? "1 deck" : "\(mix.count) decks")
        } else {
          Text("Decks")
        }
        Image(systemName: decksExpanded ? "chevron.down" : "chevron.up")
          .font(.system(size: 10, weight: .bold))
      }
      .font(.system(size: 11, weight: .semibold)).foregroundStyle(palette.accent)
      .frame(width: 66, height: 21)
      .background(palette.accent.opacity(0.08), in: .rect(cornerRadius: 6))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain).fixedSize()
    .accessibilityIdentifier("mixing-decks-toggle")
    .accessibilityLabel(label).help(label)
  }
}

private struct Thumbnail: View {
  let song: Song?
  @State private var cover: CGImage?
  var body: some View {
    Color.primary.opacity(0.065).overlay {
      if let cover {
        Image(decorative: cover, scale: 1).resizable().scaledToFill()
      } else {
        LinearGradient(colors: [Color(red: 0.08, green: 0.32, blue: 0.38), Color(white: 0.1)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
        Circle().fill(.black.opacity(0.65)).padding(5)
        ForEach([8, 11, 14], id: \.self) { inset in
          Circle().strokeBorder(.white.opacity(0.12), lineWidth: 0.7).padding(CGFloat(inset))
        }
        Circle().fill(.cyan).frame(width: 12, height: 12)
        Circle().fill(.black).frame(width: 3, height: 3)
      }
    }.clipShape(RoundedRectangle(cornerRadius: 8))
      .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.1)))
      .accessibilityHidden(true)
      .task(id: song?.id) {
        cover = nil
        guard let song else { return }
        let image = await RecordSleeve.artwork(for: song, size: 160)
        if !Task.isCancelled { cover = image }
      }
  }
}
