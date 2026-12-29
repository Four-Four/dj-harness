import Combine
import Foundation

// Project public messages at the music tools boundary. Never keep a request,
// provider response, hidden reasoning block, signature or audio attachment.
struct DirectorMessage: Identifiable, Sendable {
  typealias Sink = @MainActor @Sendable (DirectorMessage) -> Void
  let id = UUID()
  let date = Date()
  let turn: Int
  let sender: String
  let title: String
  let preview: String
  let details: String?
  let usage: DescriptionUsage?
  let receipt: String?
  struct Delivery: Sendable {
    let tool: String
    let bytes, original: Int
  }
  var delivery: Delivery?

  init(_ turn: Int, _ sender: String, _ title: String, _ text: String, data: String? = nil,
       usage: DescriptionUsage? = nil, receipt: String? = nil) {
    self.usage = usage
    self.receipt = receipt
    self.turn = turn
    self.sender = sender
    self.title = title
    let short = String(text.prefix(1100))
    preview = short == text ? text : short + "…"
    details = data ?? (short == text ? nil : text)
  }

  var size: Int { preview.utf8.count + (details?.utf8.count ?? 0) }
  var summary: String { [sender + " · " + title, preview].joined(separator: "\n") }

  static func reply(_ block: Object, model: String, turn: Int, library: Catalog) -> Self? {
    switch block["type"] as? String {
    case "message":
      let text = (block["content"] as? [Object] ?? []).compactMap { part -> String? in
        switch part["type"] as? String {
        case "output_text": return part["text"] as? String
        case "refusal": return part["refusal"] as? String
        default: return nil
        }
      }.joined(separator: "\n")
      return text.nonempty.map { Self(turn, model, block["phase"] as? String == "commentary" ? "Update" : "Reply", $0) }
    case "text":
      return (block["text"] as? String).map { Self(turn, model, "Reply", $0) }
    case "web_search_call", "server_tool_use", "web_search_tool_result":
      let search = (block["action"] ?? block["input"]) as? Object
      let query = search?["query"] as? String ?? (search?["queries"] as? [String])?.joined(separator: "\n")
      let urls = Director.webSources(in: [block]).map(\.absoluteString)
      return Self(turn, model, "Web search", ([query].compactMap { $0 } + urls).joined(separator: "\n").nonempty ?? "Search requested")
    case "function_call", "tool_use":
      guard let name = block["name"] as? String else { return nil }
      let tool = name.hasPrefix("radio.") ? String(name.dropFirst(6)) : name
      let raw = block["arguments"] as? String ?? (try? Director.json(block["input"] ?? Object())) ?? "{}"
      let args = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object) ?? [:]
      func track(_ id: String) -> String {
        guard let song = library.byID[id] else { return id }
        return [song.artist, song.title].filter { !$0.isEmpty }.joined(separator: " · ")
      }
      var text: String
      switch tool {
      case "inspect_region":
        text = track(args["id"] as? String ?? "") + " · \(args["bars"] ?? 16) bars"
      case "check_plan": text = (args["order"] as? [String] ?? []).map(track).joined(separator:" → ")
      case "compare_transitions":
        let n = (args["variants"] as? [Object])?.count ?? 0
        text = args["listen"] as? Bool == true ? "\(n) rehearsals · Matched previews requested" : "\(n) local rehearsals"
      case "listen":
        text = track(args["id"] as? String ?? "") + " · \(args["seconds"] ?? "?")s at \(args["start_seconds"] ?? "?")s"
      case "choose_tracks", "inspect_tracks":
        let tracks = (args["ids"] as? [String] ?? []).map(track)
        text = (tracks + [args["reason"] as? String, args["set_plan"] as? String].compactMap { $0 }).joined(separator: "\n")
      case "connect_tracks":
        text = (args["pairs"] as? [Object] ?? []).prefix(4).map { pair in
          track(pair["from"] as? String ?? "") + " → " + track(pair["to"] as? String ?? "") + "\n" + (pair["reason"] as? String ?? "")
        }.joined(separator: "\n\n")
      case "save_note": text = [args["key"], args["text"]].compactMap { $0 as? String }.joined(separator: "\n")
      case "save_handoff":
        text = [("Analysis handover", "analysis_handoff"), ("Playback guide", "playback_guide"),
                ("Summary", "summary"), ("Next analysis", "next_analysis")]
          .compactMap { title, key in (args[key] as? String).map { title + "\n" + $0 } }
          .joined(separator: "\n\n")
      case "fresh_context": text = args["handoff"] as? String ?? raw
      case "layer_sources":
        let ids = (args["ids"] as? [String] ?? []).map(track)
        let detail = ["stem","genre","key","query"].compactMap { args[$0] as? String }
        let tempo = (args["bpm"] as? Double).map { [String(format:"%.1f BPM",$0)] } ?? []
        let bars = (args["stem"] != nil ? ["\(args["bars"] ?? 2) bars"] : [])
        text = (detail + bars + tempo + ids).joined(separator:" · ")
        if text.isEmpty { text = "Library tools and samples" }
      case "request_stems", "compare_stems":
        let songs = (args["ids"] as? [String] ?? [args["id"] as? String ?? ""]).map(track)
        let versions = (args["choices"] as? [Object] ?? []).compactMap { choice -> String? in
          guard let stem = choice["stem"] as? String else { return nil }
          let name = (choice["id"] as? String).map(track)
          let at = (choice["start_seconds"] ?? args["start_seconds"]).map { "\($0)s" }
          return [name,stem,at,choice["stem_set"] as? String].compactMap { $0 }.joined(separator:" · ")
        }
        text = (songs + ["model","target"].compactMap { args[$0] as? String } + versions).filter { !$0.isEmpty }.joined(separator:"\n")
      case "post_chat": text = DJTurn.clean(args["message"] as? String ?? "")
      case "arrange_set":
        let sections = (args["sections"] as? [Object]) ?? []
        let action = args["schedule"] as? Bool == true ? "Schedule" : "Prepare"
        text = action + " " + String(sections.count) + (sections.count == 1 ? " section" : " sections")
      case "groovebox":
        let label = args["name"] as? String ?? args["based_on"] as? String ?? "Browse instruments"
        let lanes = (args["lanes"] as? [Object] ?? []).compactMap { lane -> String? in
          guard let name = lane["name"] as? String else { return nil }
          if let groove = lane["groove"] as? Object {
            let band = groove["band"] as? String ?? (groove["item"] == nil ? "full" : "saved")
            return name + " · " + band + " rhythm → " + (lane["sound"] as? String ?? "pad")
          }
          guard let order = lane["order"] as? [Int] else { return name }
          let cells = order.prefix(16).map { n in n == 0 ? "–" : "\(n)".replacingOccurrences(of:"-",with:"←") }
          return name + " [" + cells.joined(separator:" ") + (order.count > 16 ? " …]" : "]")
        }
        text = ([label] + lanes).joined(separator:" · ")
        if let to = args["morph_to"] as? String {
          text += " · morph to " + to + " · \(args["cycles"] ?? 4) cycles"
        }
      case "sample_bank":
        if let id = args["id"] as? String {
          let length = args["beats"].map { "\($0) beats" } ?? "\(args["seconds"] ?? "?")s"
          let slices = args["slice_beats"].map { " · \($0)-beat slices" } ?? ""
          text = (args["name"] as? String ?? "Cut") + " · " + track(id)
            + " · \(length) at \(args["start_seconds"] ?? "?")s" + slices
            + ((args["stem"] as? String).map { " · " + $0 } ?? "")
        } else if let beat = args["master_beat"] {
          let taps = (args["channels"] as? [Int])?.map { $0 == 6 ? "shared return" : "deck \($0)" }.joined(separator:" + ")
          text = (args["name"] as? String ?? "Cut") + " · " + (taps ?? "master") + " at beat \(beat) · \(args["beats"] ?? "?") beats"
        } else if let key = args["groove_key"] as? String {
          text = "Measure rhythm · " + (args["band"] as? String ?? "full") + " · " + key
        }
        else if let key = (args["hear_key"] ?? args["check_key"]) as? String {
          text = (args["hear_key"] == nil ? "Check " : "Preview ") + key
          if let lanes = args["solo_lanes"] as? [String] { text += " · solo " + lanes.joined(separator:", ") }
          if let lanes = args["mute_lanes"] as? [String] { text += " · mute " + lanes.joined(separator:", ") }
          if let beats = args["repeat_beats"] { text += " · repeat every \(beats) beats" }
          if let hit = args["hit"] as? Object { text += " · \(hit["pitch"] ?? hit["note"] ?? 0)" }
          if let bpm = args["bpm"] { text += " · \(bpm) bpm" }
        } else { text = "Browse saved cuts" }
      case "check_handoff", "rehearse_passage":
        text = "From beat \(args["beat"] ?? "?") · \(args["seconds"] ?? "?")s"
        if tool == "check_handoff" { text += " · local analysis" }
        if let solo = args["solo_parts"] as? [Int] { text += " · solo \(solo)" }
        if let mute = args["mute_parts"] as? [Int] { text += " · mute \(mute)" }
        if let passage = args["passage"] as? String { text += " · " + passage }
      case "compose_passage":
        text = (args["parts"] as? [Object] ?? []).map { row in
          let pad = (row["sampler"] as? Object)?["key"] as? String
          let source = pad.map { "Sample " + $0 } ?? track(row["id"] as? String ?? "")
          let label = "Deck \(row["deck"] ?? "?") · \(source) · beats \(row["start"] ?? "?")–\(row["end"] ?? "?")"
          return label + ((row["stem"] as? String).map { " · \($0)" } ?? "")
            + ((row["loop_beats"] as? Int).map { " · \($0)-beat loop" } ?? "")
        }.joined(separator:"\n")
        if let base = args["based_on"] as? String {
          var label = (args["edits"] as? [Object]).map { changes in
            "Edit parts " + changes.compactMap { ($0["part"] as? Int).map(String.init) }.joined(separator:", ")
          } ?? (args["full"] as? Bool == true && text.isEmpty ? "Read score" : "Revise score")
          if let parts = args["remove_parts"] as? [Int] { label = "Remove parts \(parts)" }
          if let part = args["replace_part"] as? Int { label = "Replace part \(part)" }
          text = label + " · " + base + (text.isEmpty ? "" : "\n" + text)
        }
        if let phrase = args["recall"] as? String { text = "Recall " + phrase + "\n" + text }
        if let name = args["save_as"] as? String { text += "\nSave as " + name }
      case "preview_transition", "audition_transition":
        text = ["from", "to"].compactMap { args[$0] as? String }.map(track).joined(separator: " → ")
        if tool == "audition_transition" { text += " · \(args["seconds"] ?? "?")s" }
      default:
        text = args.keys.sorted().map { key in
          let value = args[key]!
          return key + " = " + ((value as? [String])?.joined(separator: ", ") ?? String(describing: value))
        }.joined(separator: "  ·  ")
      }
      if let rows = args["mix_intents"] as? [Object],
         let edits = try? MixIntent.parse(rows, allowed: library.byID) {
        for row in rows {
          if let id = row["id"] as? String, let intent = edits[id] {
            text += "\n" + intent.summary(for: track(id))
          }
        }
      }
      return Self(turn, model, tool, text.nonempty ?? raw, data: raw)
    default: return nil
    }
  }

  static func result(_ turn: Int, tool: String, value: String, object: Object? = nil,
                     arguments: Object = [:], library: Catalog? = nil) -> Self {
    let body = object ?? (try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? Object) ?? [:]
    var text = value
    if let rows = body["rows"] as? [[String]] {
      text = (["\(rows.count.formatted()) tracks", (body["columns"] as? [String] ?? []).joined(separator: " · ")] +
        rows.prefix(3).map { $0.joined(separator: " · ") }).joined(separator: "\n")
    } else if let table = body["tracks"] as? Object,
              let columns = table["columns"] as? [String], let rows = table["rows"] as? [[Any]] {
      let labels = rows.prefix(4).map { row in
        zip(columns, row).compactMap { key, value in
          key == "artist" || key == "title" ? value as? String : nil
        }.joined(separator: " · ")
      }
      text = (["\(rows.count.formatted()) results"] + labels).joined(separator: "\n")
    } else if let items = (body["tracks"] ?? body["values"] ?? body["notes"]) as? [Object] {
      let labels = items.prefix(4).map { row in
        ["artist", "title", "name", "key", "text"].compactMap { row[$0] as? String }.joined(separator: " · ")
      }
      text = (["\(items.count.formatted()) results"] + labels).joined(separator: "\n")
    } else if let count = body["total_matches"] as? Int {
      text = "\(count.formatted()) matches" + ((body["saved_as"] as? String).map { " · Saved search “\($0)”" } ?? "")
    } else if let id = body["attached"] as? String {
      text = "Prepared clip for \(id) · \(body["seconds_left"] ?? 0)s left"
    }
    // Only report saves confirmed by the library, never a model's proposed write.
    var receipt: String?
    switch tool {
    case "save_note":
      if let key = body["saved"] as? String { receipt = "Saved note · " + key }
    case "connect_tracks":
      if let count = body["saved"] as? Int, count > 0 {
        let rejected = Set(body["rejected_indices"] as? [Int] ?? [])
        let pairs = arguments["pairs"] as? [Object] ?? []
        let examples = pairs.enumerated().compactMap { index, pair -> String? in
          guard !rejected.contains(index), let a = pair["from"] as? String, let b = pair["to"] as? String,
                let from = library?.byID[a], let to = library?.byID[b] else { return nil }
          return "\(from.title.prefix(50)) → \(to.title.prefix(50))"
        }
        let label = count == 1 ? "Saved one pairing" : "Saved \(count) pairings"
        receipt = examples.isEmpty ? label : label + " · " + examples.prefix(2).joined(separator: ", ")
      }
    case "save_handoff":
      if body["saved"] as? Bool == true {
        receipt = body["updated_playback_guide"] as? Bool == true ? "Updated research and playback guides" : "Updated research handover"
      }
    default: break
    }
    return Self(turn, RadioIdentity.title, tool, text, data: value, receipt: receipt)
  }
}

extension Director {
  // Record only new inputs. List the labels of outgoing clips, never their data.
  func showRequest(_ body: Object, turn: Int, newInputs: ArraySlice<Object>) async {
    guard let transcript else { return }
    if turn == 1, let brief = (body["instructions"] ?? body["system"]) as? String {
      await transcript(.init(turn, RadioIdentity.title, "Instructions", brief))
      if let tools = body["tools"] as? [Object] {
        let names = tools.flatMap { $0["tools"] as? [Object] ?? [$0] }
          .compactMap { ($0["name"] ?? $0["type"]) as? String }
        await transcript(.init(turn, RadioIdentity.title, "Available tools", names.joined(separator: " · "),
                               data: try? Self.json(tools)))
      }
    }
    for input in newInputs where input["role"] as? String == "user" {
      if let parts = input["content"] as? [Object] {
        for (part, next) in zip(parts, parts.dropFirst()) where next["type"] as? String == "input_audio" {
          if let label = part["text"] as? String { await transcript(.init(turn, RadioIdentity.title, "Audio attachment", label)) }
        }
      }
      guard let text = input["content"] as? String else { continue }
      let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object
      let direction = object?["purpose"] as? String ?? object?["listener_request"] as? String ?? (object?["listener_messages_oldest_first"] as? [String])?.last
      let title = object?["trigger"] as? String ?? (object == nil ? "Request" : "Library")
      await transcript(.init(turn, RadioIdentity.title, title, direction ?? text, data: object == nil ? nil : text))
    }
  }

  func showReply(_ block: Object, turn: Int, library: Catalog) async {
    guard let transcript, let entry = DirectorMessage.reply(block, model: model, turn: turn, library: library) else { return }
    await transcript(entry)
  }
}

@MainActor final class DirectorLog: ObservableObject {
  @Published private(set) var entries: [DirectorMessage] = []
  @Published private(set) var status = ""
  @Published private(set) var active = false
  private(set) var trimmed = false
  private var bytes = 0
  private var run = UUID()
  private(set) var latestAction: String?
  private(set) var lastResponse = Date()
  private(set) var replies = 0

  func clear() {
    run = UUID()
    entries = []
    bytes = 0
    trimmed = false
    status = ""
    active = false
  }

  func begin(model: String, reset: Bool = false) -> DirectorMessage.Sink {
    if reset { clear() }
    run = UUID()
    latestAction = nil
    replies = 0
    lastResponse = Date()
    active = true
    status = model
    return { [weak self, run] message in
      guard let self, self.run == run, self.active else { return }
      if message.usage != nil {
        self.replies += 1
        self.lastResponse = message.date
      } else if message.sender != RadioIdentity.title, let action = DJWork.liveLabel(for:message.title) {
        self.latestAction = action
      }
      self.bytes += message.size
      self.entries.append(message)
      while self.entries.count > 1 && (self.entries.count > 500 || self.bytes > 16 * 1024 * 1024) {
        self.trimmed = true
        self.bytes -= self.entries.removeFirst().size
      }
    }
  }

  func end(_ message: String) {
    guard active else { return }
    active = false
    status = message
  }
}

@MainActor final class DirectorConversations: ObservableObject {
  enum Tab: String, CaseIterable { case exploration = "Library", playback = "Playback" }
  @Published var tab = Tab.exploration
  let exploration = DirectorLog()
  let playback = DirectorLog()

  // Prefer a live analysis, then active playback, then the latest entry.
  var initialTab: Tab {
    if exploration.active { return .exploration }
    if playback.active { return .playback }
    guard let song = playback.entries.last else { return .exploration }
    guard let analysis = exploration.entries.last else { return .playback }
    return analysis.date >= song.date ? .exploration : .playback
  }
}
