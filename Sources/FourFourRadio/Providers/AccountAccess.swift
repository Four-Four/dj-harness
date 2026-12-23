import AppKit
import CryptoKit
import Foundation
import Security

enum DirectorAccess: String, CaseIterable {
  case apiKey, account
}

enum AccountHTTP {
  private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping (URLRequest?) -> Void
    ) { completionHandler(nil) }
  }
  static let session = URLSession(
    configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
  static func form(_ fields: [String: String]) -> Data {
    let safe = CharacterSet(
      charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    return Data(
      fields.sorted { $0.key < $1.key }.map {
        $0.key.addingPercentEncoding(withAllowedCharacters: safe)! + "=" + $0.value
          .addingPercentEncoding(withAllowedCharacters: safe)!
      }.joined(separator: "&").utf8)
  }
  static func post(_ url: URL, _ fields: [String: String]) async throws -> (Data, Int) {
    var request = URLRequest(url: url, timeoutInterval: 25)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.httpBody = form(fields)
    let (data, response) = try await session.data(for: request)
    return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
  }
  static func object(_ url: URL) async throws -> Object {
    let (data, response) = try await session.data(from: url)
    guard (response as? HTTPURLResponse)?.statusCode == 200,
      let obj = try JSONSerialization.jsonObject(with: data) as? Object
    else { throw PlayerIssue("Could not verify the OpenAI sign-in service.") }
    return obj
  }
}

extension Data {
  var base64URL: String {
    base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(
      of: "/", with: "_"
    ).replacingOccurrences(of: "=", with: "")
  }
  init?(base64URL text: String) {
    let raw = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    self.init(base64Encoded: raw + String(repeating: "=", count: (4 - raw.count % 4) % 4))
  }
}

struct ChatRegistration: Codable, Identifiable {
  struct Session: Codable {
    var access: String
    var refresh: String
    var idToken: String
    var expires: Date
    var scopes: Set<String>
  }
  let id: String
  let subject: String
  let email: String?
  var session: Session?
  var label: String { (email ?? "ChatGPT account") + " · " + id.suffix(6) }
}

enum ChatIdentity {
  static func verify(_ token: String, keys: [Object], client: String, nonce: String) throws -> (
    String, String?
  ) {
    let invalid = PlayerIssue("OpenAI sign-in identity could not be verified. Start sign-in again.")
    let parts = token.components(separatedBy: ".")
    guard parts.count == 3, let header = Data(base64URL: parts[0]),
      let payload = Data(base64URL: parts[1]),
      let signature = Data(base64URL: parts[2]),
      let h = try JSONSerialization.jsonObject(with: header) as? Object,
      let kid = h["kid"] as? String, let alg = h["alg"] as? String,
      let jwk = keys.first(where: { $0["kid"] as? String == kid }),
      (jwk["use"] as? String ?? "sig") == "sig", (jwk["alg"] as? String ?? alg) == alg
    else { throw invalid }
    let signed = Data((parts[0] + "." + parts[1]).utf8)
    switch alg {
    case "RS256":
      guard jwk["kty"] as? String == "RSA", let n = jwk["n"] as? String,
        let e = jwk["e"] as? String,
        let modulus = Data(base64URL: n), (256...1024).contains(modulus.count),
        let exponent = Data(base64URL: e), (1...8).contains(exponent.count)
      else { throw invalid }
      func der(_ tag: UInt8, _ bytes: Data) -> Data {
        var count = bytes.count
        var length: [UInt8] = []
        if count < 128 {
          length = [UInt8(count)]
        } else {
          while count > 0 {
            length.insert(UInt8(count & 255), at: 0)
            count >>= 8
          }
          length.insert(0x80 | UInt8(length.count), at: 0)
        }
        return Data([tag] + length) + bytes
      }
      func integer(_ value: Data) -> Data {
        der(2, value.first! >= 128 ? Data([0]) + value : value)
      }
      let raw = der(0x30, integer(modulus) + integer(exponent))
      let attributes =
        [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        as CFDictionary
      guard let key = SecKeyCreateWithData(raw as CFData, attributes, nil),
        SecKeyVerifySignature(
          key, .rsaSignatureMessagePKCS1v15SHA256, signed as CFData, signature as CFData, nil)
      else { throw invalid }
    case "ES256":
      guard jwk["kty"] as? String == "EC", jwk["crv"] as? String == "P-256",
        let x = (jwk["x"] as? String).flatMap(Data.init(base64URL:)), x.count == 32,
        let y = (jwk["y"] as? String).flatMap(Data.init(base64URL:)), y.count == 32,
        let key = try? P256.Signing.PublicKey(x963Representation: Data([4]) + x + y),
        let sig = try? P256.Signing.ECDSASignature(rawRepresentation: signature),
        key.isValidSignature(sig, for: signed)
      else { throw invalid }
    default: throw invalid
    }
    guard let claims = try JSONSerialization.jsonObject(with: payload) as? Object else {
      throw invalid
    }
    let aud = claims["aud"] as? [String] ?? [claims["aud"] as? String ?? ""]
    let now = Date().timeIntervalSince1970
    guard claims["iss"] as? String == "https://auth.openai.com", aud.contains(client),
      (claims["azp"] as? String ?? (aud.count == 1 ? client : "")) == client,
      let exp = claims["exp"] as? Double, exp > now,
      let issued = claims["iat"] as? Double, issued <= now + 5,
      (claims["nbf"] as? Double ?? 0) <= now + 5, claims["nonce"] as? String == nonce,
      let sub = claims["sub"] as? String, !sub.isEmpty
    else { throw invalid }
    return (sub, claims["email_verified"] as? Bool == true ? claims["email"] as? String : nil)
  }
}

enum LocalAccounts {
  static let directory = FileManager.default.urls(
    for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent(RadioIdentity.folder + "/Accounts", isDirectory: true)
  static func privateDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }
  static func store(_ data: Data, at url: URL) throws {
    var path = Array(
      url.deletingLastPathComponent().appendingPathComponent(".pending-XXXXXX").path.utf8CString)
    let fd = mkstemp(&path)
    guard fd >= 0 else { throw PlayerIssue("Could not create private sign-in storage.") }
    let temp = String(cString: path)
    defer { unlink(temp) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try handle.write(contentsOf: data)
    try handle.synchronize()
    try handle.close()
    guard rename(temp, url.path) == 0 else { throw PlayerIssue("Could not save the sign-in.") }
  }
}

struct ChatLogin {
  typealias Browser = (String, @escaping (String) -> URL) async throws -> BrowserCallback.Result
  let directory: URL
  var browser: Browser = { state, url in
    try await BrowserCallback.authorize(state: state, build: url)
  }
  var post = AccountHTTP.post
  var object = AccountHTTP.object
  init(directory: URL = LocalAccounts.directory) { self.directory = directory }
  static let resource = "https://api.openai.com/v1"
  static let usageURL = URL(string: "https://chatgpt.com/settings/usage")!
  static let endpoint = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
  static let permission = "chatgpt.tokens.use.direct"
  static func validID(_ id: String) -> Bool {
    !id.isEmpty && id != "dynamic_agent_client" && id.utf8.count <= 200
      && id.utf8.allSatisfy {
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
          || $0 == 95
      }
  }
  private func file(_ id: String) throws -> URL {
    guard Self.validID(id) else { throw PlayerIssue("Invalid ChatGPT registration.") }
    return directory.appendingPathComponent(id + ".json")
  }
  struct Profile: Identifiable {
    let id: String
    let label: String
    let connected: Bool
  }
  func profiles() -> [Profile] {
    let files =
      (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))
      ?? []
    return files.filter { $0.pathExtension == "json" }.compactMap {
      try? read($0.deletingPathExtension().lastPathComponent)
    }
    .map { Profile(id: $0.id, label: $0.label, connected: $0.session != nil) }.sorted {
      $0.label < $1.label
    }
  }
  private func read(_ id: String) throws -> ChatRegistration {
    let data = try Data(contentsOf: file(id))
    let profile = try JSONDecoder().decode(ChatRegistration.self, from: data)
    guard profile.id == id else {
      throw PlayerIssue("ChatGPT registration has changed. Sign in again.")
    }
    return profile
  }
  private func save(_ profile: ChatRegistration) throws {
    try LocalAccounts.store(JSONEncoder().encode(profile), at: file(profile.id))
  }
  // The same host can have two running builds. Serialize rotating grants across processes.
  private func locked<T>(_ operation: () async throws -> T) async throws -> T {
    try LocalAccounts.privateDirectory(directory)
    let fd = open(
      directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC,
      0o600)
    guard fd >= 0 else { throw PlayerIssue("Cannot open the local account store.") }
    defer { close(fd) }
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
      guard errno == EWOULDBLOCK || errno == EINTR else {
        throw PlayerIssue("Cannot lock the local account store.")
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    return try await operation()
  }
  static func grant(_ data: Data, previous: ChatRegistration.Session? = nil) throws
    -> ChatRegistration.Session
  {
    guard let obj = try JSONSerialization.jsonObject(with: data) as? Object,
      (obj["token_type"] as? String)?.lowercased() == "bearer",
      let access = obj["access_token"] as? String, !access.isEmpty,
      let refresh = obj["refresh_token"] as? String ?? previous?.refresh, !refresh.isEmpty,
      let id = obj["id_token"] as? String ?? previous?.idToken, !id.isEmpty,
      let lifetime = obj["expires_in"] as? Double, lifetime > 0
    else { throw PlayerIssue("The sign-in service returned an incomplete grant.") }
    let scopes =
      (obj["scope"] as? String).map { Set($0.split(separator: " ").map(String.init)) } ?? previous?
      .scopes ?? []
    guard scopes.contains(permission) else {
      throw PlayerIssue("Allow \(RadioIdentity.title) to use your ChatGPT plan during sign-in.")
    }
    return .init(
      access: access, refresh: refresh, idToken: id, expires: Date().addingTimeInterval(lifetime),
      scopes: scopes)
  }
  func signIn(existing id: String?) async throws -> ChatRegistration {
    let profile = try id.map(read)
    let host = try await locked {
      let file = directory.appendingPathComponent("host-id")
      if FileManager.default.fileExists(atPath: file.path) {
        return try String(contentsOf: file, encoding: .utf8)
      }
      let value = "urn:uuid:" + UUID().uuidString.lowercased()
      try LocalAccounts.store(Data(value.utf8), at: file)
      return value
    }
    func random() throws -> String {
      var bytes = [UInt8](repeating: 0, count: 32)
      guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
        throw PlayerIssue("Could not prepare browser sign-in.")
      }
      return Data(bytes).base64URL
    }
    let state = try random()
    let nonce = try random()
    let verifier = try random()
    let result = try await browser(state) { redirect in
      var fields = [
        "response_type": "code", "client_id": profile?.id ?? "dynamic_agent_client",
        "ext_agent_host_id": host,
        "redirect_uri": redirect,
        "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
        "resource": Self.resource,
        "state": state, "nonce": nonce, "code_challenge_method": "S256",
        "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).base64URL,
      ]
      if let profile {
        fields["login_hint"] = profile.email
        fields["id_token_hint"] = profile.session?.idToken
      } else {
        fields["agent_name_hint"] = RadioIdentity.title
      }
      var url = URLComponents(string: "https://auth.openai.com/api/accounts/authorize")!
      url.percentEncodedQuery = String(decoding: AccountHTTP.form(fields), as: UTF8.self)
      return url.url!
    }
    guard let issued = result.fields["client_id"] ?? profile?.id, Self.validID(issued),
      profile == nil || profile?.id == issued, let code = result.fields["code"], !code.isEmpty
    else { throw PlayerIssue("ChatGPT registration did not match the sign-in request.") }
    let (data, status) = try await post(
      Self.endpoint,
      [
        "grant_type": "authorization_code", "client_id": issued,
        "code": code, "code_verifier": verifier, "redirect_uri": result.redirect,
        "resource": Self.resource,
      ])
    guard status == 200 else {
      throw PlayerIssue("ChatGPT sign-in was not completed (HTTP \(status)). Start sign-in again.")
    }
    let session = try Self.grant(data)
    let jwks = try await object(URL(string: "https://auth.openai.com/.well-known/jwks.json")!)
    let (sub, email) = try ChatIdentity.verify(
      session.idToken, keys: jwks["keys"] as? [Object] ?? [], client: issued, nonce: nonce)
    guard profile == nil || profile?.subject == sub else {
      throw PlayerIssue("Select the original ChatGPT account and try again.")
    }
    let new = ChatRegistration(id: issued, subject: sub, email: email, session: session)
    try Task.checkCancellation()
    try await locked {
      if FileManager.default.fileExists(atPath: try file(issued).path),
        try read(issued).subject != sub
      {
        throw PlayerIssue("ChatGPT registration identity mismatch.")
      }
      try save(new)
    }
    return new
  }
  func accessToken(_ id: String) async throws -> String {
    try await locked {
      var profile = try read(id)
      guard let session = profile.session else {
        throw PlayerIssue("Continue with ChatGPT in Settings to reconnect.")
      }
      if session.expires.timeIntervalSinceNow > 90 { return session.access }
      let (data, status) = try await post(
        Self.endpoint,
        [
          "grant_type": "refresh_token", "client_id": id, "refresh_token": session.refresh,
          "resource": Self.resource,
        ])
      guard status == 200 else {
        throw PlayerIssue("ChatGPT could not renew access (HTTP \(status)). Reconnect in Settings.")
      }
      let fresh = try Self.grant(data, previous: session)
      profile.session = fresh
      try save(profile)
      return fresh.access
    }
  }
  func signOut(_ id: String) async throws -> Bool {
    try await locked {
      var profile = try read(id)
      guard let session = profile.session else { return true }
      var confirmed = false
      if let discovery = try? await object(
        URL(string: "https://auth.openai.com/.well-known/openid-configuration")!),
        let raw = discovery["revocation_endpoint"] as? String, let url = URL(string: raw),
        url.scheme == "https", url.host == "auth.openai.com", url.user == nil, url.password == nil
      {
        for attempt in 0..<2 {
          let status = try? await post(
            url, ["client_id": id, "token_type_hint": "refresh_token", "token": session.refresh]
          ).1
          if status == 200 {
            confirmed = true
            break
          }
          if let status, status < 500 { break }
          if attempt == 0 { try? await Task.sleep(for: .milliseconds(400)) }
        }
      }
      profile.session = nil
      try save(profile)
      return confirmed
    }
  }
}
