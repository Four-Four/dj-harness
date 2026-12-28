import AVFoundation

/// Two reusable pages cover a pitch-lock splice across a decoder boundary.
final class StereoPages {
  let file: PCMReader
  let rate: Double
  let length: Int64
  private var buffer: AVAudioPCMBuffer
  private var lastBuffer: AVAudioPCMBuffer
  private let stereo: Bool
  private var cuePosition: Double = 0
  private var firstSample: Int64 = 0
  private var endSample: Int64
  private var origin: Int64 = -1
  private var lastOrigin: Int64 = -1

  init(_ file: PCMReader) throws {
    self.file = file
    let format = file.processingFormat
    rate = format.sampleRate
    length = file.length
    endSample = file.length
    stereo = format.channelCount > 1
    guard length > 0, let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32768),
          let other = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: b.frameCapacity)
    else { throw PlayerIssue("Empty audio file.") }
    buffer = b
    lastBuffer = other
  }
  func loadPage(containing frame: Int64) throws {
    // A decoder can return a short page before EOF. Use the actual
    // coverage of each page, including when interpolating across a seam.
    guard frame >= 0, frame < length else { throw PlayerIssue("Invalid audio position.") }
    if origin >= 0, frame >= origin, frame-origin < Int64(buffer.frameLength) { return }
    if lastOrigin >= 0, frame >= lastOrigin, frame-lastOrigin < Int64(lastBuffer.frameLength) {
      swap(&buffer, &lastBuffer)
      swap(&origin, &lastOrigin)
      return
    }
    let capacity = Int64(buffer.frameCapacity)
    var base = frame / capacity * capacity
    if origin >= base && origin < frame { base = frame }
    swap(&buffer, &lastBuffer)
    lastOrigin = origin
    origin = -1
    try file.read(from:base,into:buffer)
    if frame-base >= Int64(buffer.frameLength), frame != base {
      base = frame
      try file.read(from:frame,into:buffer)
    }
    guard buffer.frameLength > 0 else {
      throw PlayerIssue("Audio ended before its declared length.")
    }
    origin = base
  }
  // Only private loop decoders set these bounds. The pitch-lock search and
  // the second tap of fractional interpolation must observe the same limits.
  func confineLoop(from cue: Double, duration: Double) {
    cuePosition = max(0,cue*rate-0.000001)
    firstSample = Int64(ceil(cuePosition))
    endSample = min(length,Int64(ceil((cue+duration)*rate-0.000001)))
  }

  func source(at position: Double) throws -> SIMD2<Float> {
    guard position >= cuePosition, position < Double(endSample) else { return .zero }
    // Hold the first in-range frame for a fractional cue. Never interpolate
    // with the previous beat or insert a zero at the attack.
    let frame = max(firstSample,Int64(position))
    guard frame < endSample else { return .zero }
    if frame < origin || frame >= origin + Int64(buffer.frameLength) {
      try loadPage(containing: frame)
    }
    let i = Int(frame - origin)
    let count = Int(buffer.frameLength)
    guard i >= 0, i < count, let x = buffer.floatChannelData else {
      throw PlayerIssue("Invalid audio position.")
    }
    let r = stereo ? 1 : 0
    let a = SIMD2(x[0][i], x[r][i])
    let fraction = Float(position - Double(frame))
    if fraction <= 0 || frame + 1 == endSample { return a }
    let b: SIMD2<Float>
    if i + 1 < count {
      b = SIMD2(x[0][i + 1], x[r][i + 1])
    } else {
      b = try source(at: Double(frame + 1))
    }
    return a + (b - a) * fraction
  }
}
