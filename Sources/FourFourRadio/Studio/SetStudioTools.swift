// SPDX-License-Identifier: MIT
import Foundation

extension PassageStudio {
  func editSet(_ args:Object,library:Catalog,active:[String:Song],root:URL = PerformanceLog.recordings) async throws -> Object {
    guard let db = library.memoryURL, let key = args["recording"] as? String, let id = UUID(uuidString:key) else {
      throw PlayerIssue("Use a recording ID from review_performance.")
    }
    let index = recordingIndex
    let project = try await Self.prepare { () -> SetStudio in
      guard let show = PerformanceLog.load(id,library:db,cache:index) else { throw PlayerIssue("Unknown set.") }
      return try SetStudio(show,root:root)
    }
    let base = try await Self.prepare { try (args["version"] as? String).map { try project.read($0) } }
    if args["version"] != nil && base == nil { throw PlayerIssue("Invalid version.") }
    let sections = project.index.sections
    switch args["action"] as? String {
    case "inspect":
      let start = max(0,min(sections.count,args["offset"] as? Int ?? 0))
      let end = min(sections.count,start+20)
      let rows: [Object] = (start..<end).map { i in
        let s = sections[i]
        var row: Object = ["section":i+1,"start_seconds":Double(s.frame)/MixDeck.hz,
          "end_seconds":i+1 < sections.count ? Double(sections[i+1].frame)/MixDeck.hz : project.show.seconds,
          "cue_seconds":s.cue,"rate":s.rate,"deck":s.lead,"delay_changes":s.moves.count]
        row["id"] = s.id
        row["incoming"] = s.incoming
        row["passage"] = s.name
        row["beat"] = s.beat
        row["recipe"] = s.recipe?.uuidString
        return row
      }
      let versions = try await Self.prepare { try project.versions() }
      var result: Object = ["recording":key,"seconds":project.show.seconds,"sections":rows,
                            "versions":versions.prefix(32).map(\.summary)]
      if end < sections.count { result["next_offset"] = end }
      if let base { result["edits"] = base.edits.map(\.info) }
      return result
    case "open":
      var recipe = args["recipe"] as? String
      var detail: Object = [:]
      if let i = args["section"] as? Int, (1...sections.count).contains(i) {
        let section = sections[i-1]
        recipe = section.recipe?.uuidString
        detail["recorded_changes"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(section))
        if recipe == nil {
          detail["editable"] = "Free play or pair. Edit gain directly or compose a replacement from these cues."
          return detail
        }
      }
      guard let recipe else { throw PlayerIssue("Choose a section or a replacement recipe.") }
      let (result,_) = try await repertoire(["action":"recall","item":recipe],library:library,active:active,
        takes:[:],nextID:"",archive:project.repository)
      return result.merging(detail) { a,_ in a }
    case "save":
      guard let title = args["name"] as? String, let start = args["start_seconds"] as? Double,
            args["end_seconds"] == nil || args["end_seconds"] is Double else {
        throw PlayerIssue("Name the new version and supply original recording times.")
      }
      let passage = (args["passage"] as? String).flatMap { drafts[$0] }
      guard args["passage"] == nil || passage != nil else { throw PlayerIssue("Unknown draft.") }
      let saved = try await Self.prepare {
        try project.save(title,base:base,start:start,end:args["end_seconds"] as? Double,deck:args["deck"] as? Int,
                         gain:(args["gain"] as? NSNumber)?.floatValue,passage:passage)
      }
      return saved.summary
    default: throw PlayerIssue("Use inspect, open or save.")
    }
  }
}
