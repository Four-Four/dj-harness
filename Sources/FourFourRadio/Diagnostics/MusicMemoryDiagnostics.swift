import Foundation

extension Diagnostics {
  static func checkMusicMemory(_ current: Song, _ next: Song, root: URL) async throws {
    let file = root.appendingPathComponent("radio-memory.sqlite")
    let catalog = Catalog([current, next], memoryURL: file)
    let note: Object = [
      "key": "After hours / instrumental version", "text": "A patient opener for late study.",
      "tags": ["Headphones", "low distraction"], "track_ids": [next.id, current.id],
      "source": "Model recollection; applies to this mix.",
    ]
    let choice: Object = [
      "ids": [next.id], "reason": "A patient opener.", "notebook": "Late study.",
    ]
    var writing = Director(provider: .openAI, model: "fixture", key: "test", web: false)
    var step = 0
    writing.transport = { request in
      func call(_ name: String, _ args: Object) throws -> Object {
        [
          "type": "function_call", "call_id": name, "name": name,
          "arguments": try Director.json(args),
        ]
      }
      let calls =
        try step == 0
        ? [call("search_library", ["title": next.title])]
        : [call("choose_tracks", choice), call("save_note", note)]
      step += 1
      return (
        try JSONSerialization.data(withJSONObject: ["output": calls]),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      )
    }
    _ = try await writing.select(
      catalog: catalog, instructions: ["Play a late set"], notes: "", history: [],
      current: current, excluded: [current.id])
    let saved = try MusicMemory(file).recall(query: "headphones", tracks: [next.id])
    try require(
      saved.count == 1 && saved[0].source.contains("recollection"),
      "atomic note survives close and a choice issued first in the same reply")
    var reading = Director(provider: .anthropic, model: "fixture", key: "test", web: false)
    step = 0
    reading.transport = { request in
      let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! Object
      let tools = body["tools"] as! [Object]
      let input = try Director.json(body["messages"]!)
      let name: String
      let args: Object
      if step == 0 {
        try require(
          tools.contains { $0["name"] as? String == "recall_notes" }
            && input.contains("patient opener"),
          "new model sees current-track note and can recall at once")
        name = "recall_notes"
        args = ["query": "HEADPHONES"]
      } else {
        let messages = body["messages"] as! [Object]
        let blocks = messages.last!["content"] as! [Object]
        let data = Data((blocks[0]["content"] as! String).utf8)
        let result = try JSONSerialization.jsonObject(with: data) as! Object
        let ids = (result["eligible_tracks"] as! [Object]).compactMap { $0["id"] as? String }
        try require(ids == [next.id], "recall rechecks play eligibility")
        name = "choose_tracks"
        args = choice
      }
      step += 1
      let block: Object = ["type": "tool_use", "id": "m\(step)", "name": name, "input": args]
      return (
        try JSONSerialization.data(withJSONObject: ["content": [block]]),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      )
    }
    let picked = try await reading.select(
      catalog: catalog, instructions: ["Use the headphone notes"],
      notes: "", history: [], current: current, excluded: [current.id])
    try require(
      picked.ids == [next.id] && step == 2, "cross-session recall supplies a verified selection")
    let db = try MusicMemory(file)
    var corrected = note
    corrected["text"] = "Listener prefers the dub to the vocal mix."
    corrected["source"] = "Listener correction"
    _ = try db.save(corrected, known: [current.id, next.id])
    try require(
      try db.count() == 1 && db.recall(query: "prefers dub").first?.source == "Listener correction",
      "a correction updates the note without duplicating it")
    try require(
      try MusicMemory(root.appendingPathComponent("other.sqlite")).count() == 0,
      "notes do not leak across libraries")
  }
}
