import SwiftUI

/// Reserve one row per deck even between mixes. A change of arrangement
/// should never resize the chat or move the prompt field.
struct DeckStrip: View {
  let mix: DeckMonitor?
  let live: Bool
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private struct Layout {
    let narrow: Bool
    var gap: CGFloat { narrow ? 7 : 13 }
    var role: CGFloat { narrow ? 77 : 102 }
    var clock: CGFloat { narrow ? 51 : 60 }
    var band: CGFloat { narrow ? 22 : 26 }
    var level: CGFloat { narrow ? 55 : 89 }
  }

  var body: some View {
    GeometryReader { proxy in
      let layout = Layout(narrow:proxy.size.width < 568)
      VStack(spacing:0) {
        headings(layout).frame(height:22)
        ForEach(1...5, id: \.self) { deck in
          Group {
            if let channel = mix?.channels.first(where: { $0.id == deck }) {
              row(channel,layout)
            } else {
              idleRow(deck,layout)
            }
          }.frame(height:25)
        }
      }
    }
    .frame(height:22+25*5)
    .padding(.bottom,7)
    .overlay(alignment:.bottom) { Divider() }
    .padding(.bottom,6)
    .accessibilityElement(children:.contain)
    .accessibilityLabel("Mixing decks")
  }

  private func headings(_ layout: Layout) -> some View {
    HStack(spacing:layout.gap) {
      HStack(spacing:7) {
        Text(mix?.name ?? "No track loaded")
          .font(.system(size:12,weight:.semibold)).foregroundStyle(.primary)
        if let mix, mix.busPeak > 0.0001 && live {
          Text("FX").font(.system(size:9,weight:.bold)).foregroundStyle(tint(5))
            .help("Shared return · " + String(format:"%.1f dBFS",20*log10(mix.busPeak)))
        }
        if let mix, let bar = mix.bar {
          Text("Bar \(bar) / \((mix.beats+3)/4)").font(.system(size:11)).monospacedDigit().fixedSize()
          if !layout.narrow && !reduceMotion {
            HStack(spacing:3) {
              ForEach(0..<4,id:\.self) { i in
                Capsule()
                  .fill(i == Int(mix.beat)%4 ? tint(mix.lead ?? 1) : Color.primary.opacity(0.13))
                  .frame(width:6,height:4)
              }
            }.accessibilityHidden(true)
          }
        }
      }
      .lineLimit(1).frame(maxWidth:.infinity,alignment:.leading)
      Text("PART").frame(width:layout.role,alignment:.leading)
      Text("TIME").frame(width:layout.clock,alignment:.trailing)
      HStack(spacing:4) {
        ForEach(["LOW","MID","HIGH"],id:\.self) { name in
          Text(name).lineLimit(1).minimumScaleFactor(0.85).frame(width:layout.band)
        }
      }.font(.system(size:layout.narrow ? 8 : 9,weight:.semibold))
        .help("EQ settings for the low, mid and high frequencies")
      Text("LEVEL").frame(width:layout.level,alignment:.leading)
        .help("Peak signal after the deck controls, before master volume")
    }
    .font(.system(size:9,weight:.semibold)).foregroundStyle(.secondary)
    .lineLimit(1)
  }

  private func idleRow(_ deck: Int, _ layout: Layout) -> some View {
    HStack(spacing:layout.gap) {
      Text("\(deck)")
        .font(.system(size:11,weight:.bold,design:.rounded))
        .frame(width:20,height:18)
        .background(Color.primary.opacity(0.07),in:.rect(cornerRadius:5))
      if deck == 5 { Text("Sampler").font(.system(size:11,weight:.medium)) }
      Spacer(minLength:0)
      HStack(spacing:4) {
        ForEach(0..<3,id:\.self) { _ in
          Capsule().fill(Color.primary.opacity(0.10)).frame(width:layout.band,height:4)
        }
      }
      Meter(peak:0,ink:.clear).frame(width:layout.level,height:9)
    }
    .opacity(0.4)
    .accessibilityHidden(true)
  }

  private func tint(_ deck: Int) -> Color {
    let dark = scheme == .dark
    switch deck {
    case 2: return dark ? Color(red:0.50,green:0.72,blue:1) : Color(red:0.14,green:0.35,blue:0.74)
    case 3: return dark ? Color(red:1,green:0.72,blue:0.38) : Color(red:0.66,green:0.33,blue:0.04)
    case 5: return dark ? Color(red:1,green:0.56,blue:0.64) : Color(red:0.73,green:0.12,blue:0.30)
    case 4: return dark ? Color(red:0.82,green:0.67,blue:1) : Color(red:0.48,green:0.26,blue:0.72)
    default: return RadioPalette(scheme:scheme).accent
    }
  }

  private func row(_ channel: DeckMonitor.Channel, _ layout: Layout) -> some View {
    let ink = tint(channel.id)
    let lead = channel.role == .lead
    let color: Color = lead ? ink : .secondary
    let detail = description(channel)
    return HStack(spacing:layout.gap) {
      HStack(spacing:8) {
        Text("\(channel.id)")
          .font(.system(size:11,weight:.bold,design:.rounded))
          .foregroundStyle(lead ? (scheme == .dark ? Color.black : .white) : ink)
          .frame(width:20,height:18)
          .background(ink.opacity(lead ? 1 : 0.13),in:.rect(cornerRadius:5))
        if let sample = channel.sample {
          VStack(alignment:.leading,spacing:2) {
            (Text(verbatim:sample.name).fontWeight(.semibold)
              + Text(verbatim:"  ·  " + (channel.otherPads.isEmpty ? channel.title : channel.otherPads.compactMap { $0.sample?.name }.joined(separator:" + "))).foregroundColor(.secondary))
              .font(.system(size:11)).lineLimit(1)
            pattern(sample,ink:ink,running:channel.active && live)
          }
        } else if let levels = channel.stemLevels, channel.active {
          VStack(alignment:.leading,spacing:1) {
            Text(verbatim:channel.title).font(.system(size:11,weight:.medium)).lineLimit(1)
            Text(verbatim:levels.label).font(.system(size:9,weight:.medium,design:.monospaced))
              .foregroundStyle(ink).lineLimit(1).minimumScaleFactor(0.75)
          }
        } else {
          (Text(verbatim:channel.title).fontWeight(lead ? .semibold : .medium)
            + Text(verbatim:channel.artist.isEmpty ? "" : "  ·  " + channel.artist).foregroundColor(.secondary))
            .font(.system(size:12)).lineLimit(1)
        }
      }.frame(maxWidth:.infinity,alignment:.leading)
      HStack(spacing:4) {
        Text(channel.part).fontWeight(lead ? .semibold : .medium)
          .foregroundStyle(color)
        if !channel.effectsLabel.isEmpty {
          Text(channel.effectsLabel).fixedSize()
            .font(.system(size:9,weight:.bold)).foregroundStyle(ink)
        }
      }.lineLimit(1).minimumScaleFactor(0.85).frame(width:layout.role,alignment:.leading)
      clock(channel,ink:ink).lineLimit(1).minimumScaleFactor(0.82)
        .frame(width:layout.clock,alignment:.trailing)
      HStack(spacing:4) {
        ForEach(0..<3,id:\.self) { i in
          let value = channel.active ? CGFloat(channel.bands[i]) : 0
          Capsule().fill(Color.primary.opacity(0.10))
            .overlay(alignment:.leading) {
              Capsule().fill(ink.opacity(0.85)).frame(width:layout.band*value)
            }
            .frame(width:layout.band,height:4)
        }
      }
      let level = (channel.active || channel.returnOnly) && live ? CGFloat(channel.summedPeak ?? channel.peak) : 0
      Meter(peak:level,ink:ink)
        .animation(reduceMotion || !live ? nil : .linear(duration:0.08),value:level)
        .frame(width:layout.level,height:9)
    }
    .font(.system(size:11)).monospacedDigit()
    .opacity((channel.active || channel.returnOnly) ? 1 : (channel.state == .finished ? 0.52 : 0.72))
    .contentShape(Rectangle())
    .help(detail)
    .accessibilityElement(children:.ignore)
    .accessibilityLabel(detail)
  }

  private func pattern(_ s: DeckMonitor.Sample, ink: Color, running: Bool) -> some View {
    Canvas { context, size in
      let width = size.width/16
      for i in 0..<16 {
        let on = s.pattern & (1 << i) != 0
        let now = running && i == s.cell
        let box = CGRect(x:CGFloat(i)*width,y:0,width:max(1,width-(i%4 == 3 ? 3 : 1)),height:size.height)
        let shade = now ? Color.primary : on ? ink : Color.primary.opacity(0.13)
        context.fill(Path(roundedRect:box,cornerRadius:1),with:.color(shade))
      }
    }.frame(maxWidth:150).frame(height:4)
  }

  @ViewBuilder private func clock(_ c: DeckMonitor.Channel, ink: Color) -> some View {
    switch c.state {
    case .waiting(let seconds):
      Text("In " + radioTime(ceil(seconds))).foregroundStyle(.secondary)
    case .finished:
      Text(c.returnOnly ? "Tail" : "Ended").foregroundStyle(.secondary)
    case .playing:
      if let s = c.sample {
        HStack(spacing:3) {
          if let slice = s.slice {
            if slice == 0 {
              Text("Rest").foregroundStyle(.secondary)
            } else {
              Image(systemName:slice < 0 ? "backward.fill" : "play.fill").font(.system(size:8))
              Text("#\(abs(slice))")
            }
          } else {
            Image(systemName:s.reverse ? "backward.fill" : "play.fill").font(.system(size:8))
            Text(s.number == 0 ? "Ready" : "\(s.number)/\(s.total)")
          }
        }.foregroundStyle(live && s.playing ? ink : Color.secondary)
      } else if let beat = c.loopBeat, let count = c.loop {
        HStack(spacing:3) {
          Image(systemName:"repeat").font(.system(size:10,weight:.semibold))
          Text("\(beat)/\(count)")
        }.foregroundStyle(ink)
      } else {
        Text(radioTime(c.seconds)).foregroundStyle(.secondary)
      }
    }
  }

  private func description(_ c: DeckMonitor.Channel) -> String {
    var lines = ["Deck \(c.id) · " + c.title, c.artist, c.part]
    if let s = c.sample {
      if let kind = s.instrument {
        lines.append("\(kind) · \(s.name)")
      } else {
        lines.append("\(s.name) · \(c.stem ?? "full recording")")
        lines.append(String(format:"Cut %.3f–%.3f s",s.source,s.source+s.length))
      }
      let cycle = s.repeatBeats.map { String(format:"Every %g beats",$0) } ?? "Once"
      lines.append("\(cycle) · \(s.total) \(s.total == 1 ? "hit" : "hits")")
      if let label = s.sliceLabel { lines.append(label) }
      if let label = s.grooveLabel { lines.append(label) }
      if s.number > 0 && s.instrument != "Pattern" && s.instrument != "Slices" && s.grooveLabel == nil {
        lines.append(String(format:"Hit %d · %@ · %+d semitones · %.0f%% velocity",
          s.number,s.reverse ? "reverse" : "forward",s.pitch,s.velocity*100))
      }
    }
    switch c.state {
    case .finished: lines.append(c.returnOnly ? "Effect return only" : "Ended")
    case .waiting(let seconds): lines.append("Starts in " + radioTime(ceil(seconds)))
    case .playing:
      if let beat = c.loopBeat, let count = c.loop { lines.append("Loop beat \(beat) of \(count)") }
      if c.sample == nil { lines.append("Track position " + radioTime(c.seconds)) }
      lines.append(String(format:"Low %.0f%%  ·  Mid %.0f%%  ·  High %.0f%%",c.bands.x*100,c.bands.y*100,c.bands.z*100))
      if let gain = c.gain { lines.append(String(format:"Fader %.0f%%",gain*100)) }
      if abs(c.filter) > 0.01 {
        lines.append((c.filter > 0 ? "High-pass" : "Low-pass") + String(format:" filter %.0f%%",abs(c.filter)*100))
      }
      if let source = c.answering { lines.append("Answers gaps on deck \(source)") }
      if let source = c.trigger { lines.append(String(format:"Duck from %d · %.1f dB reduction",source,c.reduction)) }
      if c.shared { lines.append("Shared delay and reverb") }
      if let levels = c.stemLevels {
        for (i,lane) in StemLane.allCases.enumerated() {
          lines.append(String(format:"%@ %.0f%% · Echo %.0f%% · Reverb %.0f%%",lane.rawValue.capitalized,
                              levels.gains[i]*100,levels.echo[i]*100,levels.room[i]*100))
        }
      }
      if let dub = c.shared ? mix?.busDub : c.dub {
        lines.append(String(format:"Feedback %.0f%% · repeat filter %+.2f",dub.x*100,dub.y))
      }
      if c.echo > 0.01 { lines.append(String(format:"Echo send %.0f%%",c.echo*100)) }
      if c.reverb > 0.01 { lines.append(String(format:"Reverb send %.0f%%",c.reverb*100)) }
      if live { lines.append(c.peak > 0 ? String(format:"Peak %.1f dBFS before summing",20*log10(c.peak)) : "Silent") }
    }
    for other in c.otherPads { lines.append(description(other)) }
    return lines.filter { !$0.isEmpty }.joined(separator:"\n")
  }

  private struct Meter: View, Animatable {
    var peak: CGFloat
    let ink: Color
    var animatableData: CGFloat { get { peak } set { peak = newValue } }
    var body: some View {
      Canvas { context,size in
        let count = size.width > 70 ? 18 : 11
        let spacing = size.width/CGFloat(count)
        let value = min(1,max(0,(20*log10(max(peak,0.00001))+48)/48))
        for i in 0..<count {
          let rect = CGRect(x:CGFloat(i)*spacing,y:0,width:spacing-1.5,height:size.height)
          let active = CGFloat(i) < value*CGFloat(count)
          context.fill(Path(roundedRect:rect,cornerRadius:1),with:.color(active ? ink : .primary.opacity(0.10)))
        }
      }
    }
  }
}
