import Accelerate
import AVFoundation

extension PerformanceLog.Show {
  struct Change: Sendable {
    let time: Double
    let from, to: String
    let inferred: Bool
    var info: Object { ["at_s":time,"from":from,"to":to,"first_solo_only":inferred] }
  }

  // Old logs record the sources but not which one was leading. In that case
  // report the first confirmed solo after an overlap. List order is unreliable.
  var handovers: [Change] {
    var previous: String?
    var changes = [Change]()
    for p in points {
      guard let lead = p.lead ?? (p.ids.count == 1 ? p.ids.first : nil) else { continue }
      if let old = previous, old != lead {
        changes.append(Change(time:p.time,from:old,to:lead,inferred:p.lead == nil))
      }
      previous = lead
    }
    return changes
  }
}

/// Half-second measurements of a finished recording. Keep only a compact
/// display envelope and isolated changes worth checking. Never cache PCM.
struct RecordingScan: Codable, Sendable {
  struct Change: Codable, Sendable {
    let time: Double
    let level, bass: Double
    let quiet: Bool
    var text: String {
      if quiet { return "Quiet gap · below −55 dBFS" }
      return String(format:"Level %+.1f dB  ·  Bass %+.1f dB",level,bass)
    }
    var info: Object {
      if quiet { return ["at_s":time,"quiet_gap":true] }
      return ["at_s":time,"level_delta_db":level,"low_delta_db":bass]
    }
  }

  let id: UUID
  let index: RadioAnalysisCache.FileVersion
  let recording: RadioAnalysisCache.FileVersion
  let envelope: Data
  let changes: [Change]

  private struct Band {
    let level: Double, low: Double
  }

  private static func paths(_ id: UUID, _ library: URL) -> (index:URL,scan:URL) {
    let file = library.appendingPathExtension("performances").appendingPathComponent(id.uuidString+".plist")
    return (file,file.appendingPathExtension("levels-v1"))
  }

  static func cached(_ show: PerformanceLog.Show, library: URL, root: URL = PerformanceLog.recordings) -> Self? {
    let files = paths(show.id,library)
    guard let item = RadioAnalysisCache.read(Self.self,from:files.scan,maxBytes:2_000_000),
          item.id == show.id, item.recording == show.version,
          let version = RadioAnalysisCache.FileVersion(files.index,followLinks:false),
          version.matchesAtSamePath(item.index), PerformanceLog.locate(show,root:root) != nil,
          !item.envelope.isEmpty, item.envelope.count <= 172801,
          item.changes.allSatisfy({ (0...show.seconds).contains($0.time) && $0.level.isFinite && $0.bass.isFinite })
    else { return nil }
    return item
  }

  static func run(_ show: PerformanceLog.Show, library: URL, root: URL = PerformanceLog.recordings,
                  progress: @Sendable (Int) -> Void = { _ in }) throws -> Self {
    try Task.checkCancellation()
    if let saved = cached(show,library:library,root:root) { return saved }
    let files = paths(show.id,library)
    guard let recorded = show.version, let url = PerformanceLog.locate(show,root:root),
          let version = RadioAnalysisCache.FileVersion(url,followLinks:false),
          let index = RadioAnalysisCache.FileVersion(files.index,followLinks:false),
          let stored = PerformanceLog.load(show.id,library:library),
          stored.version == recorded, stored.frames == show.frames, stored.protected == show.protected
    else { throw PlayerIssue("Recording or timeline changed. Refresh the list.") }

    let reader = try PCMReader(url), fmt = reader.processingFormat
    let rate = fmt.sampleRate
    let duration = Double(reader.length)/rate
    guard duration <= 86400, abs(duration-show.seconds) < 0.02,
          let block = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:UInt32((rate/2).rounded())),
          let samples = block.floatChannelData else { throw PlayerIssue("Cannot scan this recording.") }
    // Second-order low-pass, 130 Hz. Sum energy from the two channels
    // separately so phase cancellation cannot hide a loud bass line.
    let k = tan(Double.pi*130/rate), norm = 1/(1+sqrt(2)*k+k*k)
    let g = k*k*norm
    let coefficients = [g,2*g,g,2*(k*k-1)*norm,(1-sqrt(2)*k+k*k)*norm]
    guard let filter = vDSP_biquad_CreateSetup(coefficients,1) else { throw PlayerIssue("Cannot prepare the bass filter.") }
    defer { vDSP_biquad_DestroySetup(filter) }
    var delay = [[Float]](repeating:Array(repeating:0,count:4),count:2)
    var low = [Float](repeating:0,count:Int(block.frameCapacity))
    var bands = [Band?](), envelope = Data()
    var pos: Int64 = 0, lastPercent = -1
    let reserved = show.protected.sorted { $0.lowerBound < $1.lowerBound }
    var interval = 0
    while pos < reader.length {
      try Task.checkCancellation()
      let end = min(reader.length,pos+Int64(block.frameCapacity))
      let lo = Int(floor(Double(pos)/rate*MixDeck.hz))-960
      let hi = Int(ceil(Double(end)/rate*MixDeck.hz))+960
      while interval < reserved.count && reserved[interval].upperBound <= lo { interval += 1 }
      if interval < reserved.count && reserved[interval].lowerBound < hi {
        bands.append(nil)
        envelope.append(0)
        delay = [[Float]](repeating:Array(repeating:0,count:4),count:2)
      } else {
        try reader.readExcerpt(from:pos,into:block)
        let count = vDSP_Length(block.frameLength)
        guard Int64(count) == end-pos else { throw PlayerIssue("Recording ended during scan.") }
        var power: Float = 0, bass: Float = 0
        for channel in 0..<Int(fmt.channelCount) {
          var sum: Float = 0
          vDSP_svesq(samples[channel],1,&sum,count)
          power += sum
          vDSP_biquad(filter,&delay[channel],samples[channel],1,&low,1,count)
          vDSP_svesq(low,1,&sum,count)
          bass += sum
        }
        guard power.isFinite, bass.isFinite else { throw PlayerIssue("Invalid audio in this recording.") }
        let n = Double(count)*Double(fmt.channelCount)
        let band = Band(level:Double(power)/n,low:Double(bass)/n)
        bands.append(band)
        envelope.append(UInt8(clamping:1+Int((max(0,60+RegionAudio.db(band.level))*4).rounded())))
      }
      pos = end
      let percent = Int(100*pos/reader.length)
      if percent != lastPercent { progress(percent); lastPercent = percent }
    }
    try Task.checkCancellation()
    let findings = Self.detect(bands,interval:Double(block.frameCapacity)/rate)
    guard version == RadioAnalysisCache.FileVersion(url,followLinks:false),
          index == RadioAnalysisCache.FileVersion(files.index,followLinks:false) else {
      throw PlayerIssue("Recording changed during the scan.")
    }
    let result = Self(id:show.id,index:index,recording:recorded,envelope:envelope,changes:findings)
    RadioAnalysisCache.write(result,to:files.scan)
    return result
  }

  /// Compare two seconds either side. Keep the strongest local change within
  /// six seconds to avoid listing the same drop at consecutive half-second intervals.
  private static func detect(_ bands: [Band?], interval: Double) -> [Change] {
    guard bands.count >= 8 else { return [] }
    var candidates = [(score:Double,change:Change)]()
    func mean(_ i:Int) -> Band? {
      var level = 0.0, low = 0.0
      for j in i..<i+4 {
        guard let band = bands[j] else { return nil }
        level += band.level
        low += band.low
      }
      return Band(level:level/4,low:low/4)
    }
    for i in 4...bands.count-4 {
      guard let before = mean(i-4), let after = mean(i) else { continue }
      let time = RegionMap.rounded(Double(i)*interval)
      let l = RegionAudio.db(after.level)-RegionAudio.db(before.level)
      let b = RegionAudio.db(after.low)-RegionAudio.db(before.low)
      // A pause surrounded by music is more informative than either edge.
      guard let left = bands[i-1], let right = bands[i] else { continue }
      let gap = RegionAudio.db(right.level) < -55 && RegionAudio.db(left.level) > -35 &&
        RegionAudio.db(after.level) > -35
      let lowChange = max(before.low,after.low) > 0.0001 && abs(b) >= 8
      guard gap || abs(l) >= 5 || lowChange, max(before.level,after.level) > 0.0001 else { continue }
      // The filter continues ringing after a cut. Ranking in dB would
      // favour the first fully quiet bucket over the actual cut. Compare
      // amplitudes on both sides, using the local edge to break close calls.
      func contrast(_ signal: KeyPath<Band,Double>) -> Double {
        let sustained = abs(sqrt(before[keyPath:signal])-sqrt(after[keyPath:signal]))
        let edge = abs(sqrt(left[keyPath:signal])-sqrt(right[keyPath:signal]))
        return sustained + 0.25*edge
      }
      let score = gap ? 100 : max(abs(l) >= 5 ? contrast(\.level) : 0,lowChange ? contrast(\.low) : 0)
      let change = Change(time:time,level:RegionMap.rounded(l),bass:RegionMap.rounded(b),quiet:gap)
      if let last = candidates.last, time-last.change.time < 6 {
        if score > last.score { candidates[candidates.count-1] = (score,change) }
      } else { candidates.append((score,change)) }
    }
    return candidates.map(\.change)
  }
}
