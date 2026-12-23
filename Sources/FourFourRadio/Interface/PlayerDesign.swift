import AVFoundation
import AppKit
import ImageIO
import SwiftUI

enum RadioAppearance: String, CaseIterable {
  case auto = "Auto"
  case light = "Light"
  case dark = "Dark"
  static let key = "radioAppearance"
  @MainActor func apply() {
    switch self {
    case .auto: NSApp.appearance = nil
    case .light: NSApp.appearance = NSAppearance(named: .aqua)
    case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
    }
  }
}

private struct RadioHover: ViewModifier {
  let radius: CGFloat
  @State private var hovered = false
  @Environment(\.isEnabled) private var enabled

  func body(content: Content) -> some View {
    content.contentShape(Rectangle())
      .background(Color.primary.opacity(hovered && enabled ? 0.075 : 0), in: .rect(cornerRadius: radius))
      .onHover { hovered = $0 }
  }
}

extension View {
  func radioHover(radius: CGFloat = 8) -> some View { modifier(RadioHover(radius: radius)) }
}

struct RadioPalette {
  let scheme: ColorScheme
  private var light: Bool { scheme == .light }
  var station: Color { light ? .white : Color(white: 0.105) }
  var backdrop: Color {
    light
      ? Color(red: 0.94, green: 0.95, blue: 0.962) : Color(red: 0.052, green: 0.060, blue: 0.070)
  }
  var deck: Color {
    light
      ? Color(red: 0.90, green: 0.916, blue: 0.936) : Color(red: 0.075, green: 0.086, blue: 0.100)
  }
  var inset: Color { light ? Color.white.opacity(0.85) : Color.white.opacity(0.055) }
  var edge: Color { Color.primary.opacity(light ? 0.14 : 0.15) }
  var accent: Color {
    light ? Color(red: 0.02, green: 0.40, blue: 0.48) : Color(red: 0.38, green: 0.85, blue: 0.89)
  }
}

@MainActor enum RadioBrand {
  static let icon: NSImage? = Bundle.main.url(forResource: "DJHarness", withExtension: "icns")
    .flatMap(NSImage.init(contentsOf:))
  static let pink = Color(red: 0.91, green: 0.15, blue: 0.45)
  static let blue = Color(red: 0.13, green: 0.66, blue: 0.82)
}

struct RadioMark: View {
  var body: some View {
    Group {
      if let icon = RadioBrand.icon {
        Image(nsImage: icon).resizable().interpolation(.high)
      } else {
        Image(systemName: "slider.vertical.3").resizable().scaledToFit()
      }
    }.accessibilityHidden(true)
  }
}

enum RecordSleeve {
  nonisolated static func artwork(for song: Song, size: Int = 800) async -> CGImage? {
    func thumbnail(_ source: CGImageSource?) -> CGImage? {
      guard let source else { return nil }
      return CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: size,
        ] as CFDictionary)
    }
    if let url = song.artwork, let cover = thumbnail(CGImageSourceCreateWithURL(url as CFURL, nil))
    {
      return cover
    }
    guard !Task.isCancelled, let tags = try? await AVURLAsset(url: song.url).load(.commonMetadata),
      let item = tags.first(where: { $0.commonKey == .commonKeyArtwork }),
      let data = try? await item.load(.dataValue), data.count <= 16 * 1024 * 1024, !Task.isCancelled
    else { return nil }
    return thumbnail(CGImageSourceCreateWithData(data as CFData, nil))
  }
}

func radioTime(_ seconds: Double) -> String {
  let whole = seconds.isFinite ? Int(max(0, seconds)) : 0
  return String(format: "%d:%02d", whole / 60, whole % 60)
}

enum StationLayout {
  static let column: CGFloat = 720
  static let margin: CGFloat = 22
  static let minimumWidth: CGFloat = 490
}

// Both controls use the same track, thumb and generous hit area. Volume follows
// the pointer continuously. A seek previews the time and commits once on release.
struct RadioSlider: View {
  let value: Double
  let upper: Double
  var isPosition = false
  let change: (Double) -> Void
  @GestureState private var drag: Double?
  @State private var hover = false
  @FocusState private var focused: Bool
  @Environment(\.colorScheme) private var scheme

  private var shown: Double { max(0, min(upper, drag ?? value)) }
  private var step: Double { isPosition ? 5 : 0.05 }
  private var enabled: Bool { upper.isFinite && upper > 0 }

  var body: some View {
    HStack(spacing: 5) {
      // Reserve the full time width so 9:59 → 10:00 cannot shift the
      // seek target during a drag on a long track.
      if isPosition {
        Text(radioTime(upper)).fixedSize().hidden()
          .overlay(alignment: .leading) { Text(radioTime(shown)) }
      }
      track
      if isPosition {
        Text("−" + radioTime(upper)).fixedSize().hidden()
          .overlay(alignment: .trailing) { Text("−" + radioTime(upper - shown)) }
      }
    }
    .font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
    .focusable(enabled).focused($focused)
    .onKeyPress(.leftArrow) { adjust(-step) }
    .onKeyPress(.rightArrow) { adjust(step) }
    .accessibilityRepresentation {
      Slider(value: Binding(get: { shown }, set: change), in: 0...max(1, upper), step: isPosition ? 1 : 0.01) {
        Text(isPosition ? "Track position" : "Volume")
      }.accessibilityValue(isPosition ? radioTime(shown) : shown.formatted(.percent)).disabled(!enabled)
    }
    .help(isPosition ? "Click or drag to seek. Use the arrow keys to move five seconds." : shown.formatted(.percent))
  }

  private func adjust(_ amount: Double) -> KeyPress.Result {
    guard enabled else { return .ignored }
    change(max(0, min(upper, shown + amount)))
    return .handled
  }

  private static let inset: CGFloat = 5
  static func fraction(at x: CGFloat, width: CGFloat) -> Double {
    min(1, max(0, (x - inset) / max(1, width - 2 * inset)))
  }

  private var track: some View {
    GeometryReader { geo in
      let fullWidth = geo.size.width
      let width = max(1, fullWidth - 2 * Self.inset)
      let fill = enabled ? width * shown / upper : 0
      let color = isPosition ? RadioPalette(scheme: scheme).accent : Color(white: scheme == .light ? 0.31 : 0.8)
      let position: (CGFloat) -> Double = { x in Self.fraction(at: x, width: fullWidth) * upper }
      ZStack(alignment: .leading) {
        Capsule().fill(Color.primary.opacity(0.15)).frame(width: width, height: 4)
        Capsule().fill(color).frame(width: fill, height: 4)
        if enabled {
          Circle().fill(color).frame(width: 9, height: 9)
            .scaleEffect(hover || drag != nil ? 1.22 : 1)
            .offset(x: fill - 4.5)
        }
      }
      .padding(.horizontal, Self.inset).frame(maxHeight: .infinity).contentShape(Rectangle())
      .onHover { hover = $0 }
      .gesture(
        DragGesture(minimumDistance: 0)
          .updating($drag) { point, state, _ in state = position(point.location.x) }
          .onChanged { point in
            focused = true
            if !isPosition { change(position(point.location.x)) }
          }
          .onEnded { point in change(position(point.location.x)) }
      ).allowsHitTesting(enabled)
    }.frame(height: 24)
  }
}
