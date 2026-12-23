import AppKit
import QuartzCore

enum TickerMotion {
  static let pause = 2.5, speed = 20.0, gap = 40.0
}

/// Let Core Animation scroll the title. Audio progress changes should not
/// restart an animation, measure glyphs again or request a new layout.
final class ChannelTitleTickerView: NSView {
  private let strip = CALayer()
  private let labels = [CATextLayer(), CATextLayer()]
  private var identity = ""
  private var text: NSAttributedString?
  private var reduceMotion = false
  private var lastSize = CGSize.zero
  private(set) var measuredWidth: CGFloat = 0

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = true
    layer?.addSublayer(strip)
    for label in labels { strip.addSublayer(label) }
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
  }

  required init?(coder: NSCoder) { nil }

  func configure(title: String, identity: String, size: CGFloat, color: NSColor,
                 reduceMotion: Bool, weight: NSFont.Weight = .regular) {
    let font = NSFont.systemFont(ofSize: size, weight: weight)
    if self.identity == identity, self.reduceMotion == reduceMotion, let text,
       text.string == title, text.length > 0,
       text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == font,
       text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == color { return }
    self.identity = identity
    self.reduceMotion = reduceMotion
    setAccessibilityLabel(title)
    text = NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: color])
    measuredWidth = ceil(text?.size().width ?? 0)
    updateLayers()
  }

  override func layout() {
    super.layout()
    if bounds.size != lastSize { updateLayers() }
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    updateLayers()
  }

  static func animation(textWidth: CGFloat) -> CAKeyframeAnimation {
    let distance = textWidth + TickerMotion.gap
    let scroll = CAKeyframeAnimation(keyPath: "transform.translation.x")
    scroll.duration = TickerMotion.pause + distance / TickerMotion.speed
    scroll.keyTimes = [0, NSNumber(value: TickerMotion.pause / scroll.duration), 1]
    scroll.values = [0, 0, -distance]
    scroll.calculationMode = .linear
    scroll.repeatCount = .infinity
    return scroll
  }

  func stop() { strip.removeAnimation(forKey: "scroll") }

  private func updateLayers() {
    guard let text else { return }
    lastSize = bounds.size
    let moving = !reduceMotion && bounds.width > 0 && measuredWidth > bounds.width + 1
    let height = ceil(text.size().height)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    stop()
    strip.frame = bounds
    for (index, label) in labels.enumerated() {
      label.contentsScale = window?.backingScaleFactor ?? 2
      label.string = text
      label.isHidden = index == 1 && !moving
      label.truncationMode = moving ? .none : .end
      label.frame = CGRect(x: CGFloat(index) * (measuredWidth + TickerMotion.gap),
                           y: floor((bounds.height - height) / 2),
                           width: moving ? measuredWidth : bounds.width, height: height)
    }
    if moving { strip.add(Self.animation(textWidth: measuredWidth), forKey: "scroll") }
    CATransaction.commit()
  }
}
