import Foundation
import RadioBackend

extension ScheduledMix {
  /// Corrections are source seeks at the planned downbeat. A positive shift
  /// advances the incoming sound. Spend any missing entry room on the exit
  /// only if both the protected passages and the playhead permit it.
  mutating func advance(_ ms: Double, window: RadioMixPlacement.Window,
                        position: Double, outEnd: Double, inEnd: Double) -> Bool {
    let r = overlap.rate, d = ms / 1000
    let lower = max(max(position,window.earliestExit)-exit,(window.earliestEntry-entry)/r-d)
    let upper = min(min(outEnd,window.latestFinish)-exit-overlap.seconds,
                    (min(inEnd,window.latestArrival)-entry)/r-overlap.seconds-d)
    guard ms.isFinite, r > 0, lower <= upper + 1e-8 else { return false }
    let shift = min(max(0,lower),max(lower,upper))
    let oldEntry = entry
    exit += shift
    timing?.exitShiftMS += shift*1000
    overlap.entry = max(window.earliestEntry,entry+(d+shift)*r)
    if var lock = overlap.beatLock {
      lock.first -= (entry-oldEntry)*MixDeck.hz/r
      overlap.beatLock = lock
    }
    return true
  }

  mutating func align(_ a: CueEvidence, _ b: CueEvidence, window: RadioMixPlacement.Window,
                      position: Double, outEnd: Double, inEnd: Double) {
    var report = TimingReport(outgoing:a,incoming:b)
    let previousExit = exit
    if let offset = b.offsetMS, b.local.offsetMS != nil, overlap.beats > 0 {
      overlap.beatLock = BeatLock(first: offset*0.001*MixDeck.hz/overlap.rate,
                                  period: MixDeck.hz*overlap.seconds/Double(overlap.beats))
    }
    if let out = a.offsetMS, let inc = b.offsetMS {
      let delta = inc/overlap.rate - out
      report.predictedMS = delta
      if abs(delta) >= 1.5, abs(delta) <= 45,
         advance(delta,window:window,position:position,outEnd:outEnd,inEnd:inEnd) {
        report.appliedMS = delta
      }
    }
    report.exitShiftMS = (exit-previousExit)*1000
    timing = report
  }

  /// Used by both the offline audition and the producer's planning task.
  /// Unreadable evidence never cancels a legal mix or moves a protection limit.
  func verified(from a: TimingSource, to b: TimingSource, position: Double,
                window: RadioMixPlacement.Window, requested: MixArrangement?,
                cache: URL = BeatTiming.directory) throws -> Self {
    guard overlap.style == .automatic, overlap.matched, overlap.beats > 0 else { return self }
    var result = self
    if timing == nil {
      let count = overlap.beats
      do {
        let out = try BeatTiming(a.song.url).check(a,cue:exit,span:overlap.seconds,count:count,cache:cache)
        let inc = try BeatTiming(b.song.url).check(b,cue:entry,span:overlap.seconds*overlap.rate,count:count,cache:cache)
        result.align(out,inc,window:window,position:position,outEnd:a.duration,inEnd:b.duration)
      } catch { try Task.checkCancellation() }
    }
    try Task.checkCancellation()
    if let bars, bars >= 8 {
      let choice = requested ?? MixArrangement.choose(report:result.timing,bars:bars)
      result.overlap.arrange(choice)
    }
    return result
  }

  var performance: Object {
    var data: Object = ["arrangement":overlap.arrangement.rawValue,
                         "exit_seconds":exit,"entry_seconds":entry,"duration_seconds":overlap.seconds]
    data["alignment"] = timing?.object
    if !overlap.fx.isEmpty { data["fx"] = overlap.fx.map(\.object) }
    if overlap.style == .automatic {
      data["bass_out"] = overlap.bassOut
      data["bass_in"] = overlap.bassIn
      data["loop"] = overlap.loop?.metadata
    }
    return data
  }
}
