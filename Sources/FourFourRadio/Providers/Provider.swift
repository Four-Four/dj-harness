import Foundation
import Security

enum Provider: String, CaseIterable {
  case openAI = "OpenAI"
  case anthropic = "Anthropic"
  var presets: [String] {
    self == .openAI
      ? ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.1-terra", "gpt-6-luna", "gpt-5.4-mini"]
      : ["claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]
  }
  var defaultModel: String { self == .openAI ? "gpt-6.2-sol" : "claude-sonnet-5-5" }
  var endpoint: URL {
    URL(
      string: self == .openAI
        ? "https://api.openai.com/v1/responses" : "https://api.anthropic.com/v1/messages")!
  }
  var environmentKey: String { self == .openAI ? "OPENAI_API_KEY" : "ANTHROPIC_API_KEY" }

  func authenticate(_ request: inout URLRequest, key: String, access: DirectorAccess = .apiKey) {
    if self == .openAI || access == .account {
      request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
    } else {
      request.setValue(key, forHTTPHeaderField: "x-api-key")
    }
    if self == .anthropic {
      request.setValue(
        access == .account ? "2026-10-21" : "2023-06-01", forHTTPHeaderField: "anthropic-version")
    }
  }

  func availableModels(
    key: String, access: DirectorAccess = .apiKey,
    transport: (URLRequest) async throws -> (Data, URLResponse) = {
      try await AccountHTTP.session.data(for: $0)
    }
  ) async throws -> [String] {
    guard !key.isEmpty else {
      throw PlayerIssue("Enter your API key to load the account's models.")
    }
    var url = URLComponents(
      url: endpoint.deletingLastPathComponent().appendingPathComponent("models"),
      resolvingAgainstBaseURL: false)!
    var ids = Set<String>()
    var cursor: String?
    repeat {
      if self == .anthropic {
        url.queryItems = [URLQueryItem(name: "limit", value: "1000")]
        if let cursor { url.queryItems?.append(URLQueryItem(name: "after_id", value: cursor)) }
      }
      var req = URLRequest(url: url.url!, timeoutInterval: 30)
      authenticate(&req, key: key, access: access)
      let (data, response) = try await transport(req)
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      guard (200..<300).contains(status) else {
        throw PlayerIssue("\(rawValue) returned HTTP \(status) while loading models.")
      }
      guard let page = try JSONSerialization.jsonObject(with: data) as? Object,
        let rows = page["data"] as? [Object]
      else { throw PlayerIssue("The provider returned an unreadable model list.") }
      let oldCount = ids.count
      ids.formUnion(rows.compactMap { $0["id"] as? String })
      cursor = nil
      if self == .anthropic, page["has_more"] as? Bool == true {
        guard oldCount < ids.count, let next = page["last_id"] as? String, !next.isEmpty else {
          throw PlayerIssue("The provider returned an incomplete model list.")
        }
        cursor = next
      }
    } while cursor != nil
    return ids.sorted()
  }
}

enum KeyStore {
  private static func query(_ account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: RadioIdentity.keyService, kSecAttrAccount as String: account,
    ]
  }
  static func read(_ p: Provider) -> String {
    load(p.rawValue) ?? ProcessInfo.processInfo.environment[p.environmentKey] ?? ""
  }
  private static func load(_ account: String) -> String? {
    var q = query(account)
    q[kSecReturnData as String] = true
    var result: CFTypeRef?
    if SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data
    {
      return String(decoding: data, as: UTF8.self)
    }
    return nil
  }
  static func save(_ key: String, for p: Provider) throws {
    try store(key, account: p.rawValue)
  }
  static func databaseKey() -> String { load("rekordbox.database") ?? "" }
  static func setDatabaseKey(_ key: String) throws { try store(key, account: "rekordbox.database") }
  private static func store(_ key: String, account: String) throws {
    let q = query(account)
    let values = [kSecValueData as String: Data(key.utf8)]
    var status: OSStatus
    if key.isEmpty {
      status = SecItemDelete(q as CFDictionary)
      if status == errSecItemNotFound { return }
    } else {
      status = SecItemUpdate(q as CFDictionary, values as CFDictionary)
      if status == errSecItemNotFound {
        status = SecItemAdd(q.merging(values) { _, v in v } as CFDictionary, nil)
      }
    }
    guard status == errSecSuccess else {
      throw PlayerIssue("Keychain returned \(status). The key can still be used for this session.")
    }
  }
}
