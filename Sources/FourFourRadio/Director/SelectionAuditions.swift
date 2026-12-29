// SPDX-License-Identifier: MIT
import Foundation

extension SelectionSession {
  func auditionTool(_ toolName: String, _ args: Object, reply: ToolReply) async throws -> String? {
    var answer = "Unknown tool."
    switch toolName {
    case "find_loop_sources":
      guard dj != nil, mixPoints, director.canSendClips, clipBudget > 0, let bpm = args["target_bpm"] as? Double,
            (40...300).contains(bpm) else { answer = "Supply the target tempo and leave room to audition."; break }
      let q = librarySearchText(args["query"] as? String ?? "")
      let tools = catalog.material.compactMap { id, kind -> Song? in
        guard kind == .tool || kind == .stem, let song = catalog.byID[id],
              let tempo = song.bpm, (0.94...1.06).contains(bpm/tempo), song.analysis != nil,
              q.isEmpty || librarySearchText(song.title + " " + song.artist).contains(q) else { return nil }
        return song
      }.sorted { abs(($0.bpm ?? 0)-bpm) < abs(($1.bpm ?? 0)-bpm) }.prefix(12)
      loopIDs.formUnion(tools.map(\.id))
      answer = try Director.json(["loop_sources":tools.map(\.djSummary)])
    case "audition_transition":
      guard dj != nil, director.canSendClips, clipBudget > 0,
            let a = args["from"] as? String, let b = args["to"] as? String, a != b,
            [a,b].allSatisfy({ catalog.material[$0] == nil &&
              (seen.contains($0) || onDeck.contains($0) || research?.knows($0) == true) }),
            let from = activeByID[a] ?? catalog.byID[a], let to = activeByID[b] ?? catalog.byID[b] else {
        answer = "Use two distinct supplied music IDs within the remaining clip allowance."
        break
      }
      do {
        let previous = (args["based_on"] as? String).flatMap { delivered[$0] }
        let request = try TransitionAudition.Request(args, remaining: clipBudget,
          source: from, destination: to, enabled: mixPoints, revising:previous?.mix.overlap.loop?.request)
        let live = current?.id == a ? playback : nil
        if let live, !live.mix.isEmpty { throw PlayerIssue("This transition is already running.") }
        let session = memory != nil ? try djLibrary() : nil
        var loopSong: Song?
        if let loop = request.loop {
          guard loopIDs.contains(loop.id) || seen.contains(loop.id) || onDeck.contains(loop.id),
                let supplied = activeByID[loop.id] ?? catalog.byID[loop.id] else {
            throw PlayerIssue("Supply a known third recording ID or use find_loop_sources.")
          }
          loopSong = supplied
        }
        var base = queued.first?.id == b ? live?.schedule : nil
        if args["based_on"] != nil {
          guard let prior = previous,
                prior.from == a, prior.to == b, request.edits.isEmpty, request.style == nil else {
            throw PlayerIssue("Use a delivered audition from this turn for this pair. Omit style and mix_intents when revising it.")
          }
          base = prior.mix
        }
        let result = try await TransitionAudition.render(request, from: from, to: to,
          live: live, enabled: mixPoints, scheduled:base, loopSong:loopSong)
        try Task.checkCancellation()
        let id = "mix-\(auditions.count + 1)"
        remember(id,result.take)
        clipBudget -= request.seconds
        let offset = String(format: "%.3f", result.offset)
        let label = "Mixed audition \(id) · \(a) → \(b) · \(request.seconds)s from \(offset)s relative to mix start"
        let display = "\(id) · \(from.title.prefix(60)) → \(to.title.prefix(60)) · \(request.seconds)s"
        let mix = result.take.mix
        let p = mix.overlap
        var evidence = String(format: "out %.2f in %.2f overlap %.2fs bass %.2f/%.2f offset %.2fs",
                              mix.exit, p.entry, p.seconds, p.bassOut, p.bassIn, result.offset)
        evidence += " " + p.arrangement.rawValue
        if !p.fx.isEmpty { evidence += " · " + p.fx.map(\.summary).joined(separator:" · ") }
        if let timing = mix.timing, let delta = timing.predictedMS {
          evidence += String(format:" gap %.1f ms, advance %.1f ms",delta,timing.appliedMS+timing.advanceMS)
        }
        if let gap = result.measured?["gap_ms"] as? Double {
          evidence += String(format:" rendered %.1f ms",gap)
        }
        if let loop = p.loop {
          evidence += " loop " + loop.request.id + " at " + radioTime(loop.cue) + " · " + loop.request.summary
        }
        let clip = AudioComparison.Passage(label: label, display: display, seconds: request.seconds, part: result.part,
          trackIDs: [a,b], evidence: p.style.rawValue + " " + evidence)
        if let session { session.addAudition(clip, ids: [a,b]) }
        else { reply.attachments.append(clip) }
        answer = try Director.json(result.metadata(id: id, seconds: request.seconds, remaining: clipBudget))
      } catch {
        try Task.checkCancellation()
        answer = try Director.json(["error": (error as? PlayerIssue)?.localizedDescription ?? "Cannot render this pair.",
                                "seconds_left": clipBudget] as Object)
      }
    case "listen":
      guard clipBudget > 0 else { answer = "No music clips available."; break }
      if dj != nil, memory != nil {
        let session = try djLibrary()
        let result = try session.djResearch("listen", args, known: seen.union(onDeck))
        clipBudget = session.options.audioSeconds - session.activity.seconds
        answer = try Director.json(result)
        break
      }
      let audio = try AudioComparison.listen(args, remaining: clipBudget) { id in
        guard (seen.contains(id) || onDeck.contains(id) || research?.knows(id) == true), catalog.material[id] == nil else { return nil }
        return catalog.byID[id]
      }
      if let clip = audio.clip {
        reply.attachments.append(clip)
        clipBudget -= clip.seconds
      }
      answer = try Director.json(audio.result)
    case "preview_transition":
      let known = seen.union(onDeck)
      guard let a = args["from"] as? String, let b = args["to"] as? String, a != b,
            known.contains(a), known.contains(b), let from = catalog.byID[a], let to = catalog.byID[b] else {
        answer = "Use two different supplied IDs."
        break
      }
      let live = from.id == current?.id
      let edits: [String: MixIntent]
      do { edits = try MixIntent.parse(args["mix_intents"], allowed: [a:from, b:to]) }
      catch { answer = error.localizedDescription; break }
      var source = activeByID[a] ?? from, destination = activeByID[b] ?? to
      let changed = edits.contains { activeByID[$0.key]?.mixIntent != $0.value }
      if let edit = edits[a] { source.mixIntent = edit }
      if let edit = edits[b] { destination.mixIntent = edit }
      let planned = !changed && live && to.id == queued.first?.id ? placement : .idle
      var preview = previews.check(from: source, to: destination, live: live ? playback : nil,
                                   enabled: mixPoints, scheduled: planned)
      if !changed, live, queued.first?.id == to.id, let scheduled = playback.schedule {
        preview["scheduled_performance"] = scheduled.performance
      }
      addNotes([a, b], to: &preview, scope: .queue)
      if let prior = try? memory?.pastMixes(from: a, to: b).first { preview["previously_played"] = prior }
      answer = try Director.json(preview)
    default: return nil
    }
    return answer
  }
}
