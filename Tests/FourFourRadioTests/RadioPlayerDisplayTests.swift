import AppKit
import QuartzCore
import Testing

@testable import FourFourRadio

@Suite(.serialized) struct RadioPlayerDisplayTests {
  @Test func mixOutCountsDownAndTheEntryStaysFixed() {
    let points = MixPointStatus.ready(exit: 150, entry: 16.25, bars: 16)
    #expect(points.label(at: 120) == "Out in 0:30 · In at 0:16")
    #expect(points.label(at: 121) == "Out in 0:29 · In at 0:16")
    #expect(points.label(at: 121, compact: true) == "Out in 0:29")
    #expect(points.help.contains("Incoming cue at 0:16"))
    #expect(points.label(at: 62) == "Out in 1:28 · In at 0:16")
    #expect(points.label(at: 149.99) == "Out in 0:01 · In at 0:16")
    #expect(points.label(at: 150.01) == "Out in 0:00 · In at 0:16")
    #expect(MixPointStatus.idle.label(at: 12) == nil)
  }

  @Test @MainActor func testOverflowTicker() async throws {
    let ticker = ChannelTitleTickerView(frame: NSRect(x: 0, y: 0, width: 180, height: 30))
    let title = "A Long Track Title and Artist With an Extended Remix Credit"
    ticker.configure(
      title: title, identity: "track", size: 23, color: .white, reduceMotion: false, weight: .bold)
    guard let layers = ticker.layer?.sublayers?.first?.sublayers, layers.count == 2 else {
      throw PlayerIssue("Missing marquee text layers.")
    }
    #expect(
      ticker.measuredWidth > 180 && !layers[1].isHidden && ticker.layer?.masksToBounds == true,
      "long titles scroll within one clipped row")
    let travel = ChannelTitleTickerView.animation(textWidth: ticker.measuredWidth)
    #expect(
      travel.calculationMode == .linear
        && travel.duration == TickerMotion.pause + (ticker.measuredWidth + TickerMotion.gap)
          / TickerMotion.speed,
      "constant slow marquee speed")
    ticker.configure(
      title: title, identity: "track", size: 23, color: .white, reduceMotion: true, weight: .bold)
    #expect(
      layers[1].isHidden && ticker.accessibilityLabel() == title,
      "reduced motion and full accessible title")
    ticker.configure(
      title: "Short", identity: "track", size: 13, color: .white, reduceMotion: false)
    #expect(layers[1].isHidden, "short titles remain still")
  }
}
