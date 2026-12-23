import SwiftUI

// Use the same constant speed for the current artist and both track titles.
struct RadioMarquee: NSViewRepresentable {
  let title: String
  let trackID: String
  let size: CGFloat
  let weight: NSFont.Weight
  var secondary = false
  var fitText = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var scheme

  func makeNSView(context: Context) -> RadioTickerClip {
    RadioTickerClip(frame: .zero)
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: RadioTickerClip, context: Context)
    -> CGSize?
  {
    guard let width = proposal.width, width.isFinite else { return nil }
    let available = fitText && nsView.ticker.measuredWidth > 0 ? min(width, nsView.ticker.measuredWidth) : width
    return CGSize(width: available, height: proposal.height ?? ceil(size * 1.35))
  }

  func updateNSView(_ view: RadioTickerClip, context: Context) {
    let appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
    view.appearance = appearance
    view.reduceMotion = reduceMotion
    appearance?.performAsCurrentDrawingAppearance {
      let color =
        (secondary ? NSColor.secondaryLabelColor : NSColor.labelColor)
        .usingColorSpace(.sRGB) ?? .labelColor
      view.ticker.configure(
        title: title, identity: trackID, size: size, color: color,
        reduceMotion: reduceMotion, weight: weight)
    }
    view.updateFade()
  }
  static func dismantleNSView(_ view: RadioTickerClip, coordinator: ()) { view.ticker.stop() }
}

// Only fade text that scrolls. The ticker handles static truncation
// for Reduce Motion and caches its own measurement across output clock updates.
final class RadioTickerClip: NSView {
  let ticker = ChannelTitleTickerView(frame: .zero)
  var reduceMotion = false
  private let fade = CAGradientLayer()

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    addSubview(ticker)
    fade.startPoint = CGPoint(x: 0, y: 0.5)
    fade.endPoint = CGPoint(x: 1, y: 0.5)
    fade.colors = [NSColor.black.cgColor, NSColor.clear.cgColor]
  }
  required init?(coder: NSCoder) { nil }
  override func layout() {
    super.layout()
    ticker.frame = bounds
    updateFade()
  }
  func updateFade() {
    guard !reduceMotion, bounds.width > 0, ticker.measuredWidth > bounds.width + 1 else {
      if layer?.mask != nil { layer?.mask = nil }
      return
    }
    guard fade.frame != bounds || layer?.mask == nil else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fade.frame = bounds
    fade.locations = [NSNumber(value: max(0, 1 - 15 / Double(bounds.width))), 1]
    layer?.mask = fade
    CATransaction.commit()
  }
}
