// SPDX-License-Identifier: MIT
import Foundation

extension Director {
  var arrangeTool: Object {
    let section: Object = ["type":"object","additionalProperties":false,"properties":[
      "passage":["type":"string","description":"Reuse this prepared ID instead of supplying parts."],
      "parts":DeckPassage.partsSchema,"bus":SharedFX.schema,"chat_cues":MixChat.schema,"revisit_stems":StemWatch.schema,
      "join":["type":"string","enum":["beat","bar"],"description":"For inline parts after the first section. Set the initial lead cue to the first safe beat or downbeat after the previous section."] as Object
    ] as Object]
    return tool("arrange_set",
      "Prepare 1–4 linked scores together. Each section has compose_passage parts or a prepared passage ID. The previous final lead starts the next section. schedule:true arms all together on the current queue, replacing pending scores at the same anchors only if all fit. Default drafts only. New sections with a large source pulse mismatch stay drafts for review. Send prepared IDs to confirm.",
      ["sections":["type":"array","minItems":1,"maxItems":4,"items":section] as Object,
       "schedule":["type":"boolean"],
       "append_ids":["type":"array","items":["type":"string"],"maxItems":DJTurn.maxTracks,
        "description":"With schedule:true, optionally extend a playing queue. Link from its last track into these new eligible leads, in order. Omit existing IDs."] as Object],["sections"])
  }
}

extension PassageStudio {
  // Retrieve a value copy. A later turn can inspect or edit a pending score
  // without moving its decoder or disturbing the running performance.
  func importPending(_ id: String, dj: DJTurn) async throws {
    guard drafts[id] == nil, let control = dj.deckControl else { return }
    let snapshot = LiveSnapshot(id)
    let message = await control(.queuedScore(snapshot))
    guard let score = snapshot.score else { throw PlayerIssue(message) }
    drafts[id] = score
    pendingIDs.insert(id)
    sources.formUnion(score.clips.map { $0.song.id })
  }

  static func linkedOrder(_ scores: [DeckPassage]) throws -> [String] {
    var order = [String]()
    var previous: DeckPassage?
    var anchors = Set<String>()
    for score in scores {
      guard anchors.insert(score.first.song.id).inserted else {
        throw PlayerIssue("Use different starting tracks. Combine consecutive actions on one lead in the same section.")
      }
      if let previous {
        guard previous.continuation.id == score.first.song.id else {
          throw PlayerIssue("Start \(score.name) on \(previous.continuation.id).")
        }
        try previous.continuation.check(score,song:score.first.song)
      }
      order += score.order.dropFirst(previous == nil ? 0 : 1)
      previous = score
    }
    guard Set(order).count == order.count, order.count <= DJTurn.maxTracks else {
      throw PlayerIssue("Use up to \(DJTurn.maxTracks) distinct leads.")
    }
    return order
  }

  func arrange(_ args: Object, dj: DJTurn, library: Catalog, active: [String:Song],
               additions: [Song] = [], known: (String)->Bool) async throws -> String {
    guard let sections = args["sections"] as? [Object], (1...4).contains(sections.count),
          args["schedule"] == nil || (args["schedule"] as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() }) == true
    else { throw PlayerIssue("Give one to four sections and an optional boolean schedule.") }
    if args["append_ids"] != nil {
      guard args["schedule"] as? Bool == true, args["append_ids"] as? [String] == additions.map(\.id)
      else { throw PlayerIssue("Append requires schedule:true and eligible new leads.") }
    }
    var scores = [DeckPassage]()
    var details = [Object]()
    var order = [String]()
    for (index,section) in sections.enumerated() {
      try Task.checkCancellation()
      do {
        let score: DeckPassage
        if let id = section["passage"] as? String {
          guard section.count == 1 else { throw PlayerIssue("Use passage alone to include a prepared score.") }
          try await importPending(id,dj:dj)
          guard let prepared = drafts[id] else { throw PlayerIssue("Unknown draft ID.") }
          score = prepared
        } else {
          guard Set(section.keys).isSubset(of:["parts","bus","chat_cues","join","revisit_stems"]),
                var parts = section["parts"] as? [Object] else { throw PlayerIssue("Supply compose_passage parts.") }
          if let join = section["join"] {
            guard let kind = join as? String, ["bar","beat"].contains(kind),
                  let start = scores.last?.continuation,
                  let i = parts.firstIndex(where:{ $0["lead_beat"] as? Int == 0 }),
                  parts[i]["id"] as? String == start.id,
                  let cue = start.info()[kind == "bar" ? "earliest_downbeat_seconds" : "earliest_cue_seconds"] as? Double
            else { throw PlayerIssue("Join needs the preceding final lead and a safe beat or bar.") }
            parts[i]["cue_seconds"] = cue
          }
          var fields = section
          fields["parts"] = parts
          score = try await compose(fields,library:library,active:active,known:known)
        }
        order = try Self.linkedOrder(scores + [score])
        scores.append(score)
        var item: Object = ["passage":score.name,"bars":Double(score.draft.length)/4,
                            "anchor_seconds":score.first.cue,"next_start":score.continuation.info()]
        item["revisit_stems"] = score.revisit?.ids
        if !score.chatCues.isEmpty { item["chat_beats"] = score.chatCues.map(\.beat) }
        if !score.rhythmChecks.isEmpty { item["rhythm_checks"] = score.rhythmChecks.map(\.info) }
        if !score.possibleGaps.isEmpty { item["possible_gaps"] = score.possibleGaps }
        if !score.handoffChecks.isEmpty { item["handoff_checks"] = score.handoffChecks }
        if !score.layerChecks.isEmpty { item["layer_checks"] = score.layerChecks }
        if !score.tuningChecks.isEmpty { item["tuning_checks"] = score.tuningChecks }
        details.append(item)
      } catch {
        try Task.checkCancellation()
        let reason = (error as? PlayerIssue)?.localizedDescription ?? "Check parts, cues and sources."
        return try Director.json(["scheduled":false,"failed_section":index+1,"problem":reason,"prepared":details])
      }
    }
    var report: Object = ["scheduled":false,"lead_order":order,
                          "use_passages":scores.map(\.name),"arranged_bars":Double(scores.reduce(0){ $0+$1.draft.length })/4]
    if args["schedule"] as? Bool == true {
      guard let control = dj.deckControl else { throw PlayerIssue("No live decks.") }
      // A one-call compose-and-arm would otherwise reveal the measurement
      // only after changing playback. Keep the whole batch atomic.
      let review = scores.indices.filter { i in
        sections[i]["passage"] == nil && scores[i].rhythmChecks.contains { !$0.offsets.isEmpty }
      }
      if !review.isEmpty {
        report["review_sections"] = review.map { $0+1 }
        report["problem"] = "Source pulses differ. Review rhythm_checks before arming. Revise the draft or resubmit prepared passage IDs if intentional. Include any append_ids again."
      } else {
        let players = try await prepareRuns(scores)
        try Task.checkCancellation()
        let receipt = await control(.armBatch(players,append:additions))
        report["receipt"] = receipt
        report["scheduled"] = receipt.hasPrefix("Scheduled")
        if receipt.hasPrefix("Scheduled") {
          pendingIDs.formUnion(scores.map(\.name))
          report["appended"] = additions.map(\.id)
        }
      }
    }
    // Read readiness after arming. Cache lookups must not cost us a cue.
    let leads = try await leadStems(scores.flatMap(\.leadSources))
    var start = 0
    for i in scores.indices {
      let end = start + scores[i].leads.count
      details[i]["lead_stems"] = Array(leads[start..<end])
      start = end
    }
    report["sections"] = details
    return try Director.json(report)
  }
}
