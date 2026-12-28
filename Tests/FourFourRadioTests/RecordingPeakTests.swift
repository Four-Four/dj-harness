// SPDX-License-Identifier: MIT
import AVFoundation
import RadioBackend
import Testing
@testable import FourFourRadio

struct RecordingPeakTests {
  @Test func sampleRateConversionLeavesRoomForPeaksAndPreservesBlockTiming() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".wav")
    defer { try? FileManager.default.removeItem(at:url) }
    let writer = RadioMixRecorder()
    try writer.start(at:url,rate:48000,onFirstWrite:{},onError:{ _ in Issue.record("Recording failed") })
    let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    var n = 0
    for size in [1,29,4033,256,4096,4096,115,1,1031,4096,4096] {
      let block = try #require(AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:UInt32(size)))
      let data = try #require(block.floatChannelData)
      block.frameLength = UInt32(size)
      for i in 0..<size {
        // A phase-shifted 12 kHz test tone has sub-limit sample values
        // at 48 kHz but larger reconstructed peaks at 44.1 kHz.
        let x: Float = n < 4096 ? 0.1 : (n%4 < 2 ? 0.91 : -0.91)
        data[0][i] = x
        data[1][i] = x*0.5
        n += 1
      }
      writer.append(block)
    }
    writer.finishBeforeQuit()
    let file = try AVAudioFile(forReading:url)
    #expect(abs(Int(file.length)-Int((Double(n)*44100/48000).rounded())) <= 2)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:UInt32(file.length)))
    try file.read(into:buffer)
    let samples = try #require(buffer.floatChannelData)
    #expect(abs(samples[0][1000]-0.1) < 0.001)
    let high = 4800..<(Int(buffer.frameLength)-50)
    let count = high.filter { abs(samples[0][$0]) >= 0.99996 }.count
    let balance = high.map { abs(samples[1][$0]-0.5*samples[0][$0]) }.max() ?? 1
    print("WAV GUARD · rail samples \(count) · maximum stereo ratio error \(balance) · frames \(file.length)")
    #expect(count == 0 && balance < 0.0002)
  }
}
