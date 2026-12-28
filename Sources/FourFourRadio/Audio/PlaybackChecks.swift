import AVFoundation

/// Immutable stereo rehearsal. Start is relative to passage beat zero or
/// to the sample at which the producer actually began the scheduled overlap.
struct PlaybackReference: @unchecked Sendable {
  let id: String
  let beat: Double?
  let pair: Pair?
  let start: Int
  let pcm: AVAudioPCMBuffer
  var end: Int { start + Int(pcm.frameLength) }

  struct Pair: Sendable {
    let from: String, to: String, offset: Double
  }

  init(from: Song, to: Song, offset: Double, pcm: AVAudioPCMBuffer) {
    id = "\(from.title.prefix(36)) → \(to.title.prefix(36))"
    pair = Pair(from:from.id,to:to.id,offset:offset)
    beat = nil
    start = Int((offset*MixDeck.hz).rounded())
    self.pcm = pcm
  }

  init(_ take: RehearsalChecks.Take, period: Double) {
    pair = nil
    id = take.id
    beat = take.beat
    start = Int((take.beat * period * MixDeck.hz).rounded())
    pcm = take.pcm
  }
}

/// Compare completed buffers at a known sample position. Search for a small
/// common delay only if the raw difference matters. A periodic or weak match
/// does not identify which signal moved. Never feed this estimate to sync.
struct PlaybackCheck: Sendable {
  let passage: String, beat: Double?, pair: PlaybackReference.Pair?
  let seconds: Int, masterStart: Double
  let residual: Double, levelChange: Double
  let offset: Int?
  var outcome: String {
    if residual <= -90 { return "matches rehearsal" }
    if let offset { return String(format:"common offset %+.2f ms",Double(offset)/48) }
    return "differs from rehearsal"
  }
  var text: String {
    let position = pair.map { String(format:"%+.2fs",$0.offset) } ?? String(format:"beat %.2f",beat ?? 0)
    return String(format:"%@ · %@ · %ds · %@ · level %+.1f dB",passage,position,seconds,outcome,levelChange)
  }
  var info: Object {
    var row: Object = ["seconds":seconds,"at_s":RegionMap.rounded(masterStart),
                       "result":outcome,"difference_rms_dbfs":residual,"level_change_db":levelChange]
    if let pair {
      row["from"] = pair.from
      row["to"] = pair.to
      row["offset_seconds"] = pair.offset
    } else {
      row["passage"] = passage
      row["beat"] = beat
    }
    row["common_offset_frames"] = offset
    return row
  }

  static func measure(_ reference: PlaybackReference, window: PerformanceWindow) -> Self? {
    let n = Int(reference.pcm.frameLength)
    guard n >= 48000, n == window.pcm.frameLength, reference.pcm.format == window.pcm.format,
          window.pcm.format.channelCount == 2, let a = reference.pcm.floatChannelData,
          let b = window.pcm.floatChannelData else { return nil }
    var first = 0.0, second = 0.0, diff = 0.0
    for c in 0...1 {
      for i in 0..<n {
        let x = Double(a[c][i]), y = Double(b[c][i])
        first += x*x
        second += y*y
        diff += (x-y)*(x-y)
      }
    }
    guard first.isFinite, second.isFinite, diff.isFinite else { return nil }
    let size = Double(2*n)
    let residual = RegionAudio.db(diff/size)
    let level = RegionAudio.db(second/size)-RegionAudio.db(first/size)
    var shift: Int?
    if residual > -90, min(first,second)/size > 1e-6, diff > 0.001*first {
      // Score both channels across the excerpt. A positive lag means the
      // presented signal trails the reference. Check the entire window again
      // at the best lag before accepting it.
      func score(_ lag: Int, step: Int) -> Double {
        var aa = 0.0, bb = 0.0, ab = 0.0
        for i in stride(from:480,to:n-480,by:step) {
          for c in 0...1 {
            let x = Double(a[c][i]), y = Double(b[c][i+lag])
            aa += x*x; bb += y*y; ab += x*y
          }
        }
        return ab / sqrt(max(1e-24,aa*bb))
      }
      let stepSize = max(1,n/1537)
      let scores = (-480...480).map { score($0,step:stepSize) }
      if let peak = scores.indices.max(by:{ scores[$0] < scores[$1] }),
         peak != 480, scores[peak] >= 0.95, scores[peak] > scores[480]+0.015,
         !scores.indices.contains(where:{ abs($0-peak) > 12 && scores[$0] > scores[peak]-0.01 }),
         score(peak-480,step:1) >= 0.95 { shift = peak-480 }
    }
    return Self(passage:reference.id,beat:reference.beat,pair:reference.pair,seconds:n/48000,masterStart:window.start,
                residual:residual,levelChange:RegionMap.rounded(level),offset:shift)
  }
}

/// Bounded work on the utility queue. Reset invalidates jobs from the
/// previous ring without holding the audio producer during the comparison.
final class PlaybackChecks: @unchecked Sendable {
  private let lock = NSLock()
  private let queue = DispatchQueue(label:"DJHarness.rehearsal-checks",qos:.utility)
  private var generation = 0, pending = 0
  private var results = [PlaybackCheck]()
  var recent: [PlaybackCheck] { lock.withLock { results } }
  func reset() { lock.withLock { generation &+= 1; results.removeAll() } }

  func submit(_ reference: PlaybackReference, at frame: Int, in mix: RecentMix) {
    let token: Int? = lock.withLock {
      guard pending < 4 else { return nil }
      pending += 1
      return generation
    }
    guard let token else { return }
    queue.async { [weak mix] in
      defer { self.lock.withLock { self.pending -= 1 } }
      guard let mix, let actual = try? mix.review(start:Double(frame)/MixDeck.hz,
                                                  seconds:Int(reference.pcm.frameLength)/48000),
            actual.moments.allSatisfy({ $0.passage == (reference.pair == nil ? reference.id : nil) }),
            let result = PlaybackCheck.measure(reference,window:actual) else { return }
      self.lock.withLock {
        guard self.generation == token else { return }
        self.results.append(result)
        if self.results.count > 12 { self.results.removeFirst() }
      }
    }
  }
}
