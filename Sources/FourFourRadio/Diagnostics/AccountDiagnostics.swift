import CryptoKit
import Foundation

extension Diagnostics {
  static func checkAccountAccess(in root: URL) async throws {
    let callback = "/auth/callback?code=test&state=pending"
    try await require(
      BrowserCallback.callback(callback, state: "pending")?["code"] == "test", "loopback callback")
    try await require(BrowserCallback.callback(callback, state: "other") == nil, "callback state")
    try await require(
      BrowserCallback.callback(callback + "&state=pending", state: "pending") == nil,
      "duplicate callback parameter")
    let models = try await ChatModel.list(token: "test") { req in
      try require(
        req.value(forHTTPHeaderField: "Authorization") == "Bearer test",
        "ChatGPT catalog authorization")
      let rows = [
        ["slug": "private", "visibility": "hide"],
        ["slug": "available", "display_name": "Plan model", "visibility": "list"],
      ]
      return (
        try JSONSerialization.data(withJSONObject: ["models": rows]),
        HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      )
    }
    try require(
      models.map(\.id) == ["available"] && models[0].name == "Plan model", "plan model picker")
    let completed =
      "data: "
      + (try Director.json([
        "type": "response.completed", "response": ["status": "completed", "output": []],
      ]))
    var stream = AccountStream()
    try require(try stream.terminal(completed) != nil, "completed stream")
    let incomplete = "data: " + (try Director.json(["type": "response.incomplete"]))
    try require(
      (try? stream.terminal(incomplete)) == nil, "incomplete stream produces no selection")
    try await checkRegistration(in: root)
    try await checkConsole(in: root)
  }

  private static func checkConsole(in root: URL) async throws {
    let executable = root.appendingPathComponent("test-ant")
    let profile = root.appendingPathComponent("test-console")
    let script = """
      #!/bin/sh
      set -eu
      test "$1" = auth
      test -z "${ANTHROPIC_API_KEY:-}"
      test -n "$ANTHROPIC_CONFIG_DIR"
      cd "$ANTHROPIC_CONFIG_DIR"
      case "$2" in
        login) test "$3 $4" = "--profile radio" && touch connected ;;
        print-credentials) test -f connected && test "$3 $4 $5" = "--access-token --profile radio" && echo test-workspace-token ;;
        logout) test "$3 $4" = "--profile radio" && rm connected ;;
        *) exit 1 ;;
      esac
      """
    try script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    _ = try await ConsoleLogin.run(["login"], executable: executable, config: profile)
    let token = try await ConsoleLogin.run(
      ["print-credentials", "--access-token"], executable: executable, config: profile)
    try require(token == "test-workspace-token", "local CLI profile issues workspace token")
    _ = try await ConsoleLogin.run(["logout"], executable: executable, config: profile)
    let disconnected = try? await ConsoleLogin.run(
      ["print-credentials", "--access-token"], executable: executable, config: profile)
    try require(disconnected == nil, "local CLI profile disconnect")
  }

  private static func checkRegistration(in root: URL) async throws {
    // Exercise the same RSA signing algorithm and public-key format as OpenAI, with a temporary test key.
    func openssl(_ arguments: [String]) throws {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
      process.currentDirectoryURL = root
      process.arguments = arguments
      process.standardError = FileHandle.nullDevice
      try process.run()
      process.waitUntilExit()
      try require(process.terminationStatus == 0, "OpenSSL test fixture")
    }
    try openssl(["genrsa", "-out", "test.pem", "2048"])
    try openssl([
      "rsa", "-in", "test.pem", "-RSAPublicKey_out", "-outform", "DER", "-out", "pub.der",
    ])
    let external = try Data(contentsOf: root.appendingPathComponent("pub.der"))
    let prefix = Data([0x30, 0x82, 0x01, 0x0a, 0x02, 0x82, 0x01, 0x01, 0x00])
    try require(
      external.starts(with: prefix) && external.suffix(5) == Data([2, 3, 1, 0, 1]),
      "RSA test key format")
    let jwk: Object = [
      "kid": "test", "kty": "RSA", "alg": "RS256",
      "n": external.dropFirst(prefix.count).prefix(256).base64URL, "e": "AQAB",
    ]
    let account = "oaiapp_test"
    let redirect = "http://127.0.0.1:9123/auth/callback"
    var nonce = ""
    var challenge = ""
    var stableHost = ""
    var reauthorizations = 0
    var revocations = 0
    var refreshes = 0
    var expired = true
    let dir = root.appendingPathComponent("radio-accounts")
    var login = ChatLogin(directory: dir)
    login.browser = { state, build in
      let url = build(redirect)
      let pairs = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
      let q = Dictionary(uniqueKeysWithValues: pairs.map { ($0.name, $0.value ?? "") })
      try require(
        url.host == "auth.openai.com" && q["state"] == state && q["code_challenge_method"] == "S256"
          && q["redirect_uri"] == redirect && q["resource"] == ChatLogin.resource,
        "browser authorization")
      if stableHost.isEmpty {
        stableHost = q["ext_agent_host_id"] ?? ""
        try require(
          stableHost.hasPrefix("urn:uuid:") && q["agent_name_hint"] == RadioIdentity.title
            && q["client_id"] == "dynamic_agent_client", "registration")
      } else {
        reauthorizations += 1
        try require(
          q["ext_agent_host_id"] == stableHost && q["client_id"] == account
            && q["agent_name_hint"] == nil && q["nonce"] != nonce,
          "reuse registration with fresh nonce")
      }
      nonce = q["nonce"]!
      challenge = q["code_challenge"]!
      return .init(fields: ["code": "test-code", "client_id": account], redirect: redirect)
    }
    login.object = { url in
      if url.path.hasSuffix("/jwks.json") { return ["keys": [jwk]] }
      return ["revocation_endpoint": "https://auth.openai.com/api/accounts/oauth/revoke"]
    }
    login.post = { url, params in
      try require(params["client_id"] == account, "use issued client")
      if url.path.hasSuffix("/revoke") {
        revocations += 1
        try require(params["token"] == "rotated", "revoke latest renewable grant")
        return (Data(), 200)
      }
      try require(
        url == ChatLogin.endpoint && params["resource"] == ChatLogin.resource,
        "token endpoint and audience")
      if params["grant_type"] == "refresh_token" {
        refreshes += 1
        try require(
          params["refresh_token"] == "first" && params["scope"] == nil, "refresh preserves grant")
        let obj: Object = [
          "token_type": "bearer", "access_token": "renewed", "refresh_token": "rotated",
          "expires_in": 3600,
        ]
        return (try JSONSerialization.data(withJSONObject: obj), 200)
      }
      try require(
        params["grant_type"] == "authorization_code" && params["redirect_uri"] == redirect
          && params["code"] == "test-code", "code exchange parameters")
      let digest = Data(SHA256.hash(data: Data((params["code_verifier"] ?? "").utf8))).base64URL
      try require(digest == challenge, "PKCE verification")
      let now = Date().timeIntervalSince1970
      let header = try JSONSerialization.data(withJSONObject: ["alg": "RS256", "kid": "test"])
        .base64URL
      let claims: Object = [
        "iss": "https://auth.openai.com", "sub": "listener", "aud": account, "iat": now,
        "exp": now + 3600, "nonce": nonce,
      ]
      let payload = try JSONSerialization.data(withJSONObject: claims).base64URL
      let signed = Data((header + "." + payload).utf8)
      try signed.write(to: root.appendingPathComponent("message"))
      try openssl(["dgst", "-sha256", "-sign", "test.pem", "-out", "signature", "message"])
      let signature = try Data(contentsOf: root.appendingPathComponent("signature"))
      let jwt = header + "." + payload + "." + signature.base64URL
      try require(
        (try? ChatIdentity.verify(jwt, keys: [jwk], client: account, nonce: "different")) == nil,
        "reject wrong identity nonce")
      let obj: Object = [
        "token_type": "bearer", "access_token": "original", "refresh_token": "first",
        "expires_in": expired ? 1 : 3600, "scope": ChatLogin.permission, "id_token": jwt,
      ]
      return (try JSONSerialization.data(withJSONObject: obj), 200)
    }
    let first = try await login.signIn(existing: nil)
    try require(
      first.id == account && login.profiles().map(\.id) == [account], "persist registered account")
    let fileAttrs = try FileManager.default.attributesOfItem(
      atPath: dir.appendingPathComponent(account + ".json").path)
    try require(
      (fileAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600, "private credential record")
    let token = try await login.accessToken(account)
    let cached = try await ChatLogin(directory: dir).accessToken(account)
    try require(
      token == "renewed" && cached == token && refreshes == 1,
      "persist rotated grant across launches")
    try require(try await login.signOut(account) && revocations == 1, "remote revocation")
    try require(login.profiles().first?.connected == false, "clear local grant")
    expired = false
    _ = try await login.signIn(existing: account)
    try require(reauthorizations == 1 && login.profiles().count == 1, "reconnect existing account")
  }
}
