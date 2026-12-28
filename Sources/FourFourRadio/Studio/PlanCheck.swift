import Foundation

/// Resolve final directions before allocating any players. A draft may have
/// been rehearsed before the DJ supplied entry, exit and protected times.
struct PlanCheck {
  var scores = [DeckPassage]()
  var takes = [TransitionTake]()
  var issues = [String]()

  var report: Object {
    var result: Object = ["compatible":issues.isEmpty,"conflicts":issues,"passages":scores.map(\.name),
                          "pairs":takes.map { [$0.from,$0.to] }]
    let gaps = scores.compactMap { score -> Object? in
      let ranges = score.possibleGaps
      return ranges.isEmpty ? nil : ["passage":score.name,"ranges":ranges]
    }
    if !gaps.isEmpty { result["possible_gaps"] = gaps }
    return result
  }

  static func inspect(scores: [DeckPassage], takes: [TransitionTake],
                      songs: [String:Song], intents: [String:MixIntent], order: [String]? = nil) -> Self {
    var inputs = songs
    for (id,intent) in intents { inputs[id]?.mixIntent = intent }
    func consecutive(_ ids: [String]) -> Bool {
      guard let order else { return true }
      guard let first = ids.first, let i = order.firstIndex(of:first) else { return false }
      return order[i...].starts(with:ids)
    }

    var check = Self()
    var exits = Set<String>()
    for score in scores {
      do {
        guard consecutive(score.order) else {
          throw PlayerIssue("\(score.name) needs consecutive leads \(score.order.joined(separator:" → ")).")
        }
        try score.checkDirections(inputs)
        let owned = score.order.dropLast()
        if let id = owned.first(where:{ exits.contains($0) }) {
          throw PlayerIssue("\(score.name) repeats an exit already assigned to \(id).")
        }
        exits.formUnion(owned)
        check.scores.append(score)
      } catch { check.issues.append(error.localizedDescription) }
    }

    for take in takes {
      let key = take.from + " → " + take.to
      guard consecutive([take.from,take.to]), let a = inputs[take.from], let b = inputs[take.to] else {
        check.issues.append("\(key) needs adjacent leads in that order.")
        continue
      }
      guard !exits.contains(take.from) else {
        check.issues.append("\(key) already has a passage or audition for that exit. Use one.")
        continue
      }
      guard take.fits(a,b,enabled:true) else {
        let p = take.mix
        let reason: String
        if p.exit < a.mixIntent.earliestExit { reason = String(format:"start the exit at %.3fs or later",a.mixIntent.earliestExit) }
        else if p.exit + p.overlap.seconds > (a.mixIntent.exitBefore ?? .infinity) + 0.00001 {
          reason = String(format:"finish the exit by %.3fs",a.mixIntent.exitBefore ?? 0)
        } else if p.entry < (b.mixIntent.enterAfter ?? 0) {
          reason = String(format:"enter at %.3fs or later",b.mixIntent.enterAfter ?? 0)
        } else { reason = String(format:"finish arrival by %.3fs",b.mixIntent.latestArrival) }
        check.issues.append("\(key) conflicts with the final directions. Revise the audition to \(reason).")
        continue
      }
      if let prior = check.scores.first(where:{ $0.continuation.id == take.from }),
         take.mix.exit + PassageStart.tolerance < prior.continuation.ready {
        check.issues.append(String(format:"%@ overlaps %@. Exit at %.3fs or later.",key,prior.name,prior.continuation.ready))
        continue
      }
      if let next = check.scores.first(where:{ $0.first.song.id == take.to }),
         !take.mix.overlap.releases(by:next.first.cue) {
        check.issues.append(String(format:"%@ has not settled at %@. Move that cue to %.3fs or later.",
                                   key,next.name,take.mix.overlap.readyPosition))
        continue
      }
      exits.insert(take.from)
      check.takes.append(take)
    }
    return check
  }
}

extension PassageStudio {
  /// An optional dry run on explicit proposed leads. Never arms a player,
  /// opens a file, spends clip seconds or changes the live queue.
  func checkPlan(_ args: Object, library: Catalog, active: [String:Song],
                 delivered: [String:TransitionTake], known: (String) -> Bool) throws -> Object {
    guard let order = args["order"] as? [String], (1...DJTurn.maxTracks+1).contains(order.count),
          Set(order).count == order.count else { throw PlayerIssue("Supply distinct lead IDs in playing order.") }
    var songs = [String:Song]()
    for id in order {
      guard known(id), let song = active[id] ?? library.byID[id], library.material[id] == nil else {
        throw PlayerIssue("Use known lead records in order.")
      }
      songs[id] = song
    }
    let directions = try MixIntent.parse(args["mix_intents"],allowed:songs)
    let drafts = try plans(args["use_passages"])
    let ids = args["use_auditions"] as? [String] ?? []
    guard (args["use_auditions"] == nil || args["use_auditions"] is [String]), ids.count <= 8,
          ids.allSatisfy({ delivered[$0] != nil }) else { throw PlayerIssue("Use returned audition IDs.") }
    var check = PlanCheck.inspect(scores:drafts,takes:ids.compactMap { delivered[$0] },
                                  songs:songs,intents:directions,order:order)
    do { try PassageRack().validate(check.scores,live:nil,order:order.compactMap { songs[$0] }) }
    catch { check.issues.append(error.localizedDescription) }
    return check.report
  }
}
