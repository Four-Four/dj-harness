// SPDX-License-Identifier: MIT
import Foundation
import Testing
@testable import FourFourRadio

struct ReferenceTests {
  // No provider, library or payment account. Set DJ_REFERENCE_DIR to an
  // existing folder to export the actual instructions and expanded tools.
  @MainActor @Test func offlineListenerReference() async throws {
    let f = PassageTests()
    defer { try? FileManager.default.removeItem(at:f.root) }
    let songs = try f.library()
    var engine = Director(provider:.openAI,model:"gpt-6.3-astra",key:"fixture",web:false)
    let folder = ProcessInfo.processInfo.environment["DJ_REFERENCE_DIR"].map { URL(fileURLWithPath:$0) }
    let domain = "dj-reference-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName:domain))
    defer { defaults.removePersistentDomain(forName:domain) }
    let ledger = DJSpending(defaults)
    ledger.configure(.openAI,engine.model,.apiKey)
    var dj = DJTurn(messages:[],playing:true,canSchedule:true,deckControl:{ _ in "Ready" },stems:RadioStems(render:{ _ in [:] },report:{ _ in }),playedSet:PlayedSet(),inbox:ListenerInbox { _ in true })
    let tools = engine.tools(allowed:nil,includeWeb:false,hasMemory:true,playbackAudio:true,
                             mixPoints:true,dj:dj,hasAuditions:true)
    let data = try JSONSerialization.data(withJSONObject:tools,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
    let json = String(decoding:data,as:UTF8.self)
    for field in ["groove_only","answer","morph_to","channels","sample_key","transpose","check_plan","compare_stems","revisit_stems"] {
      #expect(json.contains("\"\(field)\""))
    }
    dj.spending = ledger
    engine.transport = { request in
      let payload = try #require(request.httpBody)
      let body = try #require(JSONSerialization.jsonObject(with:payload) as? Object)
      let brief = try AstraPayload.developer(body)
      let sent = try #require(body["tools"] as? [Object])
      let schema = try Director.json(sent)
      // Same fixture was 5,692 words and 118,378 bytes in build 139. Bound
      // both so that shifting the entire manual into schemas cannot pass.
      #expect(brief.split(whereSeparator: \.isWhitespace).count <= 1300)
      #expect(payload.count < 96000)
      #expect(brief.contains("tool_help") && brief.contains("recent_layers"))
      #expect(!brief.contains("morph_to") && !brief.contains("channel_ranges") && !brief.contains("answer:"))
      #expect(schema.contains("morph_to") && schema.contains("channel_ranges") && schema.contains("answer"))
      #expect(!schema.contains("SLICE_SET"))
      if let folder {
        print("DJ reference: \(brief.split(whereSeparator: \.isWhitespace).count) words, \(brief.utf8.count) brief bytes, \(sent.count) tools, \(try Director.json(sent).utf8.count) tool bytes, \(payload.count) total request bytes")
        try (brief+"\n").write(to:folder.appendingPathComponent("example-brief.txt"),atomically:true,encoding:.utf8)
        try (json+"\n").write(to:folder.appendingPathComponent("tool-schemas.json"),atomically:true,encoding:.utf8)
      }
      let answer: Object = ["type":"function_call","name":"reply","arguments":"{\"message\":\"Ready\"}","call_id":"docs"]
      let reply: Object = ["output":[answer],"usage":["input_tokens":1000,"output_tokens":100]]
      return (try JSONSerialization.data(withJSONObject:reply),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let result = try await engine.select(catalog:Catalog(Array(songs.values)),instructions:[],notes:"",history:["b"],
      current:songs["a"],excluded:["a"],queued:[],clipSeconds:12,mixPoints:true,dj:dj)
    #expect(result.replyOnly)
  }
}
