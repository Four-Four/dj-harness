import Foundation
import Testing

@testable import FourFourRadio

struct AnthropicSelectionTests {
  // Stand in for the provider's prefix check. Every signed reply binds the
  // system prompt, tool definitions, earlier messages and returned blocks.
  @Test(arguments: DirectorAccess.allCases, [false, true])
  func signedHistorySurvivesSearchAndFinalChoice(access: DirectorAccess, web: Bool) async throws {
    let song = Song(id: "track", title: "Night Drive", url: URL(fileURLWithPath: "/fixture/night.wav"))
    var director = Director(provider: .anthropic, model: "fixture", key: "test-key", web: web, access: access)
    director.accountToken = { "test-grant" }
    var previousTools: NSArray?
    var previousSystem: String?
    var signedMessages: [Object] = []
    var calls = 0

    director.transport = { request in
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let messages = try #require(body["messages"] as? [Object])
      let tools = try #require(body["tools"] as? [Object])
      let system = try #require(body["system"] as? String)
      if let previousTools {
        guard previousTools.isEqual(to: tools), system == previousSystem,
          NSArray(array: signedMessages).isEqual(to: Array(messages.prefix(signedMessages.count)))
        else {
          let error: Object = ["error": ["message": "Invalid signature in thinking block. The tools or messages differ."]]
          return (try JSONSerialization.data(withJSONObject: error),
            HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
        }
        let result = try #require(messages.dropFirst(signedMessages.count).first?["content"] as? [Object])
        #expect(result.first?["type"] as? String == "tool_result")
        #expect(result.first?["tool_use_id"] as? String == "call-\(calls)")
      } else {
        #expect(messages.count == 1 && messages.first?["role"] as? String == "user")
        let context = try #require(messages.first?["content"] as? String)
        #expect(context.contains("Earlier station reply") && context.contains("Keep it melodic"))
      }
      let names = tools.compactMap { $0["name"] as? String }
      #expect(names.contains("web_search") == web)
      calls += 1
      let closing = calls == 4
      if closing {
        #expect((messages.last?["content"] as? String)?.contains("choose_tracks") == true)
      }
      let args: Object = closing
        ? ["ids": [song.id], "reason": "Matches the direction", "notebook": "Melodic"]
        : ["query": song.title]
      let blocks: [Object] = [
        ["type": "thinking", "thinking": "", "signature": "thinking-\(calls)"],
        ["type": "redacted_thinking", "data": "opaque-\(calls)"],
        ["type": "tool_use", "id": "call-\(calls)", "name": closing ? "choose_tracks" : "search_library", "input": args],
      ]
      previousTools = NSArray(array: tools)
      previousSystem = system
      signedMessages = messages + [["role": "assistant", "content": blocks]]
      return (try JSONSerialization.data(withJSONObject: ["content": blocks, "stop_reason": "tool_use"]),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    let pick = try await director.select(catalog: Catalog([song]), instructions: ["Keep it melodic"],
      notes: "An existing station notebook", history: [], current: nil, excluded: [], lastReply: "Earlier station reply")
    #expect(calls == 4 && pick.ids == [song.id])
  }

  @Test func switchProvidersThenResumeAPausedClaudeReply() async throws {
    let song = Song(id: "offered", title: "Night Drive", url: URL(fileURLWithPath: "/fixture/night.wav"))
    let catalog = Catalog([song])
    let args: Object = ["ids": [song.id], "reason": "Try this track", "notebook": "Favor late-night sets"]
    func reply(_ object: Object, to request: URLRequest) throws -> (Data, URLResponse) {
      (try JSONSerialization.data(withJSONObject: object),
       HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    var chat = Director(provider: .openAI, model: "fixture", key: "", web: false, access: .account)
    chat.accountToken = { "test-grant" }
    chat.streamTransport = { request in
      let output: [Object] = [
        ["type": "reasoning", "encrypted_content": "opaque-chatgpt-only"],
        ["type": "function_call", "call_id": "first", "namespace": "radio", "name": "choose_tracks",
         "arguments": try Director.json(args)],
      ]
      return try reply(["output": output], to: request)
    }
    let first = try await chat.select(catalog: catalog, instructions: ["Play house"], notes: "",
      history: [], current: nil, excluded: [], queued: [song])

    var claude = Director(provider: .anthropic, model: "fixture", key: "test", web: true)
    var calls = 0
    claude.transport = { (request: URLRequest) async throws -> (Data, URLResponse) in
      let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? Object)
      let messages = try #require(body["messages"] as? [Object])
      calls += 1
      if calls == 1 {
        #expect(messages.count == 1)
        let context = try #require(messages.first?["content"] as? String)
        #expect(context.contains(first.notes) && context.contains(first.reason))
        #expect(!context.contains("opaque-chatgpt-only"))
      }
      if calls == 7 {
        let content: [Object] = [
          ["type": "thinking", "thinking": "", "signature": "paused-signature"],
          ["type": "server_tool_use", "id": "srvtoolu_1", "name": "web_search", "input": ["query": "Night Drive"]],
        ]
        return try reply(["content": content, "stop_reason": "pause_turn"], to: request)
      }
      let closing = calls == 8
      if closing {
        #expect(messages.last?["role"] as? String == "assistant")
        let blocks = try #require(messages.last?["content"] as? [Object])
        #expect(blocks.first?["signature"] as? String == "paused-signature")
      }
      let toolInput: Object = closing ? args : ["field": "genre"]
      let tool: Object = ["type": "tool_use", "id": "tool-\(calls)",
        "name": closing ? "choose_tracks" : "browse_library",
        "input": toolInput]
      return try reply(["content": [tool], "stop_reason": "tool_use"], to: request)
    }
    let next = try await claude.select(catalog: catalog, instructions: ["Play house"], notes: first.notes,
      history: [], current: nil, excluded: [], queued: [song], lastReply: first.reason)
    #expect(calls == 8 && next.ids == first.ids)
  }
}
