import AVFoundation

/// Audition gain applies only to a new mono preview. The stereo renders used
/// by playback, local measurements and later verification stay untouched.
enum ListeningComparison {
  struct Candidate {
    let pcm: AVAudioPCMBuffer
    let label: String
    let tracks: [String]
    let seconds: Int
  }
  struct Result {
    let clip: AudioComparison.Passage
    let gainDB: Double
  }

  static func match(_ versions: [Candidate]) throws -> [Result] {
    guard (2...4).contains(versions.count) else { throw PlayerIssue("Choose 2–4 versions.") }
    var levels = [Double]()
    var target = 0.12
    for version in versions {
      try Task.checkCancellation()
      let pcm = version.pcm, n = Int(pcm.frameLength)
      guard pcm.format.channelCount == 2, pcm.format.sampleRate == MixDeck.hz,
            (1...12).contains(version.seconds), n == 48000*version.seconds,
            let samples = pcm.floatChannelData else { throw PlayerIssue("Incomplete comparison window.") }
      var sum = 0.0, peak = 0.0
      for i in 0..<n {
        let x = Double(samples[0][i]+samples[1][i])*0.5
        sum += x*x
        peak = max(peak,abs(x))
      }
      let rms = sqrt(sum/Double(n))
      guard rms.isFinite, rms >= 0.001 else {
        throw PlayerIssue("A version is nearly silent in mono. Choose another window.")
      }
      levels.append(rms)
      target = min(target,rms,0.9*rms/peak)
    }
    return try zip(versions,levels).enumerated().map { index, pair in
      try Task.checkCancellation()
      let (version,rms) = pair
      let copy = try PerformanceWindow.buffer(frames:Int(version.pcm.frameLength))
      let gain = target/rms
      guard let src = version.pcm.floatChannelData, let dst = copy.floatChannelData else {
        throw PlayerIssue("Cannot prepare comparison audio.")
      }
      for i in 0..<Int(version.pcm.frameLength) {
        let x = (src[0][i]+src[1][i])*Float(gain*0.5)
        dst[0][i] = x
        dst[1][i] = x
      }
      copy.frameLength = version.pcm.frameLength
      let tag = "Version \(index+1) · \(version.label) · RMS matched for comparison"
      let audio = try AudioComparison.encode(copy,seconds:version.seconds)
      return Result(clip:.init(label:tag,display:tag,seconds:version.seconds,part:audio,
                               trackIDs:version.tracks,evidence:tag),gainDB:RegionMap.rounded(20*log10(gain)))
    }
  }
}
