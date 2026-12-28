// SPDX-License-Identifier: MIT
import Accelerate
import AVFoundation
import CryptoKit

/// Per-stem stereo power at 100 ms intervals. Grid and cue decisions stay
/// outside the cache, so changing the grid never requires another decode.
struct StemEnvelope: Codable {
  typealias Version = RadioAnalysisCache.FileVersion
  let version: Version
  let length: Double
  let step: Double
  let levels: Data   // 0 means quiet. Each successive count adds half a dB from −100.

  static func measure(_ url: URL, cache: URL?, protected: [Range<Double>]) throws -> Self {
    try Task.checkCancellation()
    guard PassageIndex.local(url), let version = Version(url) else { throw PlayerIssue("Stem unavailable.") }
    let file = try PCMReader(url)
    let fmt = file.processingFormat, rate = fmt.sampleRate
    let hop = Int((rate/10).rounded()), step = Double(hop)/rate
    let duration = Double(file.length)/rate
    guard duration <= 86400 else { throw PlayerIssue("Stem is too long to scan.") }
    let count = (Int(file.length)+hop-1)/hop
    let path = protected.isEmpty ? cache.map { root in
      let key = SHA256.hash(data:Data(url.path.utf8)).map { String(format:"%02x",$0) }.joined()
      return root.appendingPathComponent("StemLevels-v1/"+key+".plist")
    } : nil
    if let path, let hit = RadioAnalysisCache.read(Self.self,from:path,maxBytes:1_000_000),
       hit.version.matchesAtSamePath(version), hit.length == duration, hit.step == step,
       hit.levels.count == count { return hit }

    guard let block = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:UInt32(20*hop)) else { throw PlayerIssue("Cannot read this stem.") }
    var levels = Data(capacity:count)
    let excluded = protected.sorted { $0.lowerBound < $1.lowerBound }
    var next = 0
    while levels.count < count {
      try Task.checkCancellation()
      let start = levels.count
      while next < excluded.count && excluded[next].upperBound <= Double(start)*step { next += 1 }
      var bins = min(20,count-start)
      if next < excluded.count {
        while bins > 0 && Double(start+bins)*step > excluded[next].lowerBound { bins -= 1 }
        if bins == 0 { levels.append(0); continue }
      }
      // readExcerpt fills the buffer. Limit its capacity near protected material.
      let pcm: AVAudioPCMBuffer
      if bins == 20 { pcm = block }
      else if let short = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:UInt32(bins*hop)) { pcm = short }
      else { throw PlayerIssue("Cannot prepare the end of the stem.") }
      let pos = Int64(start*hop)
      try file.readExcerpt(from:pos,into:pcm)
      guard let samples = pcm.floatChannelData, Int64(pcm.frameLength) == min(Int64(pcm.frameCapacity),file.length-pos)
      else { throw PlayerIssue("Stem changed during analysis.") }
      for i in 0..<bins {
        let n = min(hop,Int(pcm.frameLength)-i*hop)
        var total = 0.0
        for c in 0..<Int(fmt.channelCount) {
          var energy: Float = 0
          vDSP_svesq(samples[c].advanced(by:i*hop),1,&energy,vDSP_Length(n))
          total += Double(energy)
        }
        guard total.isFinite else { throw PlayerIssue("Invalid stem levels.") }
        let db = RegionAudio.db(total/(Double(n)*Double(fmt.channelCount)))
        levels.append(UInt8(clamping:Int(((db+100)*2).rounded())))
      }
    }
    try Task.checkCancellation()
    guard Version(url) == version else { throw PlayerIssue("Stem changed during analysis.") }
    let value = Self(version:version,length:duration,step:step,levels:levels)
    if let path { RadioAnalysisCache.write(value,to:path) }
    return value
  }

  struct Phrase {
    let start, end, first, db, score: Double
    let active: Int
    let grid: Bool
    let quietIn, quietOut: Bool
  }

  func phrases(_ song: Song, bars: Int, bpm: Double?, count: Int) throws -> [Phrase] {
    guard let peak = levels.max(), peak >= 110 else { return [] }
    let threshold = max(96,Int(peak)-40)
    var input = song
    if let url = song.analysis, !PassageIndex.local(url) { input.analysis = nil }
    let grid = BeatAnalysis.grid(for:input)
    let down = grid.indices.filter { grid[$0].downbeat }
    let clock = RegionClock(input,down.map { grid[$0].time },nil)
    guard clock.hasGrid || clock.hasTempo else { return [] }
    var candidates = [Phrase]()
    let limit = clock.hasGrid ? clock.down.count-bars : Int(length*clock.bpm/240)-bars+1
    guard limit > 0 else { return [] }
    for i in 1...limit {
      if i.isMultiple(of:32) { try Task.checkCancellation() }
      let a = clock.boundary(i), b = clock.boundary(i+bars)
      guard a >= 0, b + 0.015 < length, b > a,
            !song.mixIntent.protected.contains(where:{ $0.overlaps(a..<b) }) else { continue }
      let period = (b-a)/Double(4*bars)
      if let bpm {
        let beat = 60/bpm
        if clock.hasGrid {
          let j = down[i-1]
          guard down[i+bars-1] == j+4*bars,
                DeckPassage.fitsSync(grid,from:j,count:4*bars,rate:(b-a)/(Double(4*bars)*beat),beat:beat)
          else { continue }
        } else if !(0.94...1.06).contains(period/beat) { continue }
      }
      let lo = Int((a/step).rounded(.up)), hi = min(levels.count,Int((b/step).rounded(.down)))
      guard hi > lo else { continue }
      var first: Int?, audible = 0, power = 0.0
      for j in lo..<hi {
        let level = Int(levels[j])
        power += Self.power[level]
        if level >= threshold {
          if first == nil { first = j }
          audible += 1
        }
      }
      guard let first, audible >= min(3,hi-lo) else { continue }
      let fraction = Double(audible)/Double(hi-lo)
      let db = RegionAudio.db(power/Double(hi-lo))
      guard db > -50 else { continue }
      func quiet(_ j: Int) -> Bool {
        guard j >= 0 && j < levels.count else { return false }
        let time = Double(j)*step
        return Int(levels[j]) < threshold && !song.mixIntent.protected.contains { $0.overlaps(time..<(time+step)) }
      }
      // A gap either side makes a phrase easier to lift without cutting a word.
      let intro = quiet(lo-2) && quiet(lo-1)
      let tail = quiet(hi) && quiet(hi+1)
      let score = db + 6*fraction + (intro ? 2 : 0) + (tail ? 2 : 0)
      candidates.append(Phrase(start:a,end:b,first:Double(first)*step,db:db,score:score,
                               active:Int((fraction*100).rounded()),grid:clock.hasGrid,quietIn:intro,quietOut:tail))
    }
    var found = [Phrase]()
    for p in candidates.sorted(by:{ $0.score == $1.score ? $0.start < $1.start : $0.score > $1.score }) {
      if found.contains(where:{ $0.start < p.end && p.start < $0.end }) { continue }
      found.append(p)
      if found.count == count { break }
    }
    return found
  }
  private static let power = (0...255).map { pow(10,(Double($0)*0.5-100)/10) }
}
