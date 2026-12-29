// SPDX-License-Identifier: MIT
import Foundation

extension SelectionSession {
  func libraryTool(_ toolName: String, _ args: Object, reply: ToolReply) async throws -> String? {
    var answer = "Unknown tool."
    switch toolName {
    case "connect_tracks", "review_saved_work", "library_coverage", "save_handoff", "fresh_context":
      guard dj != nil, memory != nil else { break }
      do {
        let session = try djLibrary()
        let known = seen.union(onDeck).union(history.suffix(20).filter { catalog.byID[$0] != nil })
        let result = try session.djResearch(toolName, args, known: known)
        if toolName == "connect_tracks", (result["saved"] as? Int ?? 0) > 0 {
          changedNotes = true
          noteCount = max(1, noteCount)
        }
        answer = try Director.json(result)
      } catch {
        try Task.checkCancellation()
        memoryIssue = error.localizedDescription
        answer = error.localizedDescription
      }
    case "recall_notes":
      guard let memory else {
        answer = "Library memory is unavailable."
        break
      }
      do {
        let offset = max(0, args["offset"] as? Int ?? 0)
        let notes = try memory.recall(
          query: args["query"] as? String ?? "", tracks: args["track_ids"] as? [String] ?? [],
          offset: offset, limit: 9)
        let page = notes.prefix(8)
        var offered = Set<String>()
        let songs = page.flatMap(\.trackIDs).compactMap { id -> Song? in
          guard !blocked.contains(id), !recent.contains(id), offered.insert(id).inserted else {
            return nil
          }
          return catalog.byID[id]
        }.prefix(20)
        seen.formUnion(songs.map(\.id))
        var response: Object = [
          "notes": page.map(\.json), "eligible_tracks": songs.map(metadata),
        ]
        if notes.count > page.count { response["next_offset"] = offset + page.count }
        answer = try trackResults(response)
      } catch { answer = error.localizedDescription }
    case "save_note":
      guard let memory else {
        answer = "Library memory is unavailable."
        break
      }
      do {
        let known = seen.union(onDeck).union(
          history.suffix(20).filter { catalog.byID[$0] != nil })
        if dj != nil { _ = try djLibrary() }
        let key = try memory.save(args, known: known, analysis: dj != nil)
        changedNotes = true
        noteCount = max(1, noteCount)
        memoryIssue = nil
        answer = try Director.json(["saved": key])
      } catch {
        memoryIssue = error.localizedDescription
        answer = error.localizedDescription
      }
    case "browse_library":
      answer = try Director.json(catalog.browse(args, excluding: searchExcluded.union(recent)))
    case "explore_connections":
      guard let id = args["seed_id"] as? String,
            seen.contains(id) || onDeck.contains(id) || history.suffix(20).contains(id) else {
        answer = "Use an ID from playback, recent history, the queue or a library result."
        break
      }
      let route = MusicGraph.Route(rawValue: args["route"] as? String ?? "") ?? .explore
      let matches = (research?.library.graph ?? catalog.graph).connections(from: id, in: catalog, excluding: unavailable,
        route: route, filters: args, rotation: rotation)
      seen.formUnion(matches.map(\.id))
      reply.matchedSearch = reply.matchedSearch || !matches.isEmpty
      var result: Object = ["tracks": matches.map { match -> Object in
        var row = metadata(match.song)
        row["links"] = match.reasons
        return row
      }]
      addNotes(matches.map(\.id), to: &result, scope: .candidates)
      answer = try trackResults(result)
    case "list_tracks":
      searchCount += 1
      let scope: DJSearchSets.Query?
      do { scope = try dj?.searches.query(args) }
      catch let issue as PlayerIssue { answer = issue.localizedDescription; break }
      var listing: Object
      if dj != nil && memory != nil {
        // The research cursor must survive a queue change or a library shuffle.
        let session = try djLibrary()
        listing = try session.perform("list_tracks", args, scope:scope)
        let ids = Set((listing["rows"] as? [[String]] ?? []).compactMap(\.first))
        seen.formUnion(ids.subtracting(searchExcluded.union(recent)))
        if scope?.countOnly != true { listing["research_only_ids"] = Array(ids.subtracting(seen)) }
      } else {
        listing = try LibraryExploration.Session.catalogue(args, in: catalog, director: director,
          excluding: searchExcluded.union(recent), offered: &seen, scope:scope)
      }
      dj?.searches.save(scope,into:&listing)
      reply.matchedSearch = reply.matchedSearch || (listing["total_matches"] as? Int ?? 0) > 0
      answer = try Director.json(listing)
    case "search_library":
      searchCount += 1
      let repeatRequested =
        listenerTurn && args["include_recent"] as? Bool == true
        && ["query", "title", "artist"].contains { key in
          let names = args[key] as? [String] ?? (args[key] as? String).map { [$0] } ?? []
          return names.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
      let scope: DJSearchSets.Query?
      do { scope = try dj?.searches.query(args) }
      catch let issue as PlayerIssue { answer = issue.localizedDescription; break }
      let page = catalog.rankedPage(
        args, excluding: repeatRequested ? excluded : searchExcluded.union(recent), startingAt: start,
        requestedMaterial: requested, scope:scope)
      reply.matchedSearch = reply.matchedSearch || page.total > 0
      seen.formUnion(page.rows.map(\.id))
      seen.formUnion(page.toInspect.map(\.id))
      var response: Object = scope?.countOnly == true ? ["total_matches":page.total] : page.response(catalog: catalog, compact: compact)
      dj?.searches.save(scope,into:&response)
      if scope?.countOnly != true { addNotes((page.rows + page.toInspect).map(\.id), to: &response, scope: .candidates) }
      answer = try trackResults(response)
    case "find_passages":
      guard dj != nil, mixPoints else { break }
      searchCount += 1
      let request = args, skip = searchExcluded.union(recent)
      do {
        let page = try await PassageStudio.prepare { [catalog] in try catalog.passageIndex.search(request,in:catalog,excluding:skip,includeLayers:true) }
        let ids = (page["rows"] as? [Object] ?? []).compactMap { $0["id"] as? String }
        let music = ids.filter { catalog.material[$0] == nil }
        seen.formUnion(music)
        studio.sources.formUnion(ids)
        reply.matchedSearch = reply.matchedSearch || !music.isEmpty
        answer = try Director.json(page)
      } catch let issue as PlayerIssue { answer = issue.localizedDescription }
    case "inspect_region":
      guard dj != nil, let id = args["id"] as? String,
            seen.contains(id) || onDeck.contains(id) || research?.knows(id) == true || studio.sources.contains(id),
            let song = activeByID[id] ?? catalog.byID[id] else {
        answer = "Use a known recording ID."
        break
      }
      do {
        let request = args
        answer = try await PassageStudio.prepare { try Director.json(RegionMap.inspect(song,args:request)) }
      } catch {
        try Task.checkCancellation()
        answer = (error as? PlayerIssue)?.localizedDescription ?? "Could not inspect this region."
      }
    case "inspect_tracks":
      guard let ids = args["ids"] as? [String], (1...4).contains(ids.count),
        Set(ids).count == ids.count, ids.allSatisfy({ seen.contains($0) || $0 == current?.id || research?.knows($0) == true })
      else {
        answer =
          "Use one to four distinct ids from search results or the currently playing track."
        break
      }
      var details: [Object] = []
      for id in ids {
        try Task.checkCancellation()
        if let song = catalog.byID[id] ?? current.flatMap({ $0.id == id ? $0 : nil }) {
          if inspected[id] == nil {
            inspected[id] = try TrackInspection.details(song, cache: catalog.analysisCache)
          }
          if var detail = inspected[id] {
            addNotes([id], to: &detail, scope: .candidates)
            details.append(detail)
          }
        }
      }
      answer = try Director.json(details)
    default: return nil
    }
    return answer
  }
}
