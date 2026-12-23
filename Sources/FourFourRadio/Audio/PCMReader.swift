import AVFoundation
import AudioToolbox

/// Same source-frame seek convention as 4/4's playlist cue decoder.
/// ExtAudioFile reports unavailable codecs and failed seeks as recoverable errors.
final class PCMReader {
  private let handle: ExtAudioFileRef
  let processingFormat: AVAudioFormat
  let length: Int64
  private var nextFrame: Int64 = 0
  init(_ url: URL) throws {
    var ref: ExtAudioFileRef?
    try Self.check(ExtAudioFileOpenURL(url as CFURL, &ref))
    guard let ref else { throw PlayerIssue("Cannot open audio file.") }
    do {
      var source = AudioStreamBasicDescription()
      var size = UInt32(MemoryLayout.size(ofValue: source))
      try Self.check(
        ExtAudioFileGetProperty(ref, kExtAudioFileProperty_FileDataFormat, &size, &source))
      var frames: Int64 = 0
      size = UInt32(MemoryLayout.size(ofValue: frames))
      try Self.check(
        ExtAudioFileGetProperty(ref, kExtAudioFileProperty_FileLengthFrames, &size, &frames))
      guard frames > 0, (8000...384000).contains(source.mSampleRate),
        (1...8).contains(source.mChannelsPerFrame),
        let format = AVAudioFormat(
          standardFormatWithSampleRate: source.mSampleRate,
          channels: min(2, source.mChannelsPerFrame))
      else { throw PlayerIssue("Unsupported source format.") }
      var client = format.streamDescription.pointee
      try Self.check(
        ExtAudioFileSetProperty(
          ref, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout.size(ofValue: client)),
          &client))
      handle = ref
      length = frames
      processingFormat = format
    } catch {
      ExtAudioFileDispose(ref)
      throw error
    }
  }
  deinit { ExtAudioFileDispose(handle) }
  func read(from frame: Int64, into buffer: AVAudioPCMBuffer) throws {
    if frame != nextFrame { try Self.check(ExtAudioFileSeek(handle, frame)) }
    var count = min(buffer.frameCapacity, UInt32(clamping: length - frame))
    buffer.frameLength = count
    try Self.check(ExtAudioFileRead(handle, &count, buffer.mutableAudioBufferList))
    nextFrame = frame + Int64(count)
    buffer.frameLength = count
  }
  // Offline excerpts can span a decoder's internal packet boundary. A short
  // read before EOF is valid. Leave real-time playback's single read unchanged.
  func readExcerpt(from frame: Int64, into buffer: AVAudioPCMBuffer) throws {
    try read(from: frame, into: buffer)
    let target = min(buffer.frameCapacity, UInt32(clamping: length - frame))
    while buffer.frameLength < target {
      try Task.checkCancellation()
      let offset = buffer.frameLength
      guard let tail = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: target - offset),
            let destination = buffer.floatChannelData, let source = tail.floatChannelData
      else { throw PlayerIssue("Could not allocate an audio excerpt.") }
      try read(from: frame + Int64(offset), into: tail)
      guard tail.frameLength > 0 else { break }
      for channel in 0..<Int(processingFormat.channelCount) {
        destination[channel].advanced(by: Int(offset)).update(from: source[channel], count: Int(tail.frameLength))
      }
      buffer.frameLength += tail.frameLength
    }
  }
  private static func check(_ status: OSStatus) throws {
    if status == kAudioFormatUnsupportedDataFormatError {
      throw PlayerIssue("This Mac’s Core Audio decoder could not open the audio format.")
    }
    guard status == noErr else {
      throw PlayerIssue("Core Audio could not decode this file (\(status)).")
    }
  }
}
