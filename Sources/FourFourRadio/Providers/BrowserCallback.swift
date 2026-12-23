import AppKit
import Network

/// A temporary IPv4 loopback listener. Only a matching, single-use callback may finish the attempt.
@MainActor final class BrowserCallback {
  struct Result {
    let fields: [String: String]
    let redirect: String
  }
  let state: String
  let listener: NWListener
  private var redirect = ""
  private var waiting: CheckedContinuation<Result, Error>?
  private var connections: [ObjectIdentifier: NWConnection] = [:]
  private var timeout: Task<Void, Never>?
  private var accepted = false
  private init(state: String) throws {
    self.state = state
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    listener = try NWListener(using: parameters)
  }
  static func authorize(state: String, build: @escaping (String) -> URL) async throws -> Result {
    let attempt = try BrowserCallback(state: state)
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        attempt.waiting = continuation
        attempt.listener.stateUpdateHandler = { status in
          Task { @MainActor in
            guard attempt.waiting != nil else { return }
            switch status {
            case .ready:
              guard attempt.redirect.isEmpty, let port = attempt.listener.port else { return }
              attempt.redirect = "http://127.0.0.1:\(port.rawValue)/auth/callback"
              if !NSWorkspace.shared.open(build(attempt.redirect)) {
                attempt.finish(.failure(PlayerIssue("Could not open your browser.")))
              }
            case .failed:
              attempt.finish(.failure(PlayerIssue("Could not start local browser sign-in.")))
            default: break
            }
          }
        }
        attempt.listener.newConnectionHandler = { conn in
          Task { @MainActor in
            guard attempt.waiting != nil, attempt.connections.count < 12 else {
              conn.cancel()
              return
            }
            attempt.connections[ObjectIdentifier(conn)] = conn
            conn.start(queue: .main)
            attempt.receive(conn, bytes: Data())
          }
        }
        attempt.listener.start(queue: .main)
        attempt.timeout = Task {
          do {
            try await Task.sleep(for: .seconds(180))
            attempt.finish(.failure(PlayerIssue("Sign-in timed out. Try again in Settings.")))
          } catch {}
        }
      }
    } onCancel: {
      Task { @MainActor in attempt.finish(.failure(CancellationError())) }
    }
  }
  static func callback(_ target: String, state: String) -> [String: String]? {
    guard target.hasPrefix("/auth/callback?"), let parts = URLComponents(string: target),
      parts.path == "/auth/callback",
      parts.fragment == nil
    else { return nil }
    var fields: [String: String] = [:]
    for pair in parts.queryItems ?? [] {
      guard let v = pair.value, fields.updateValue(v, forKey: pair.name) == nil else { return nil }
    }
    guard fields["state"] == state else { return nil }
    return fields
  }
  private func receive(_ conn: NWConnection, bytes: Data) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, done, err in
      Task { @MainActor in
        guard self.connections[ObjectIdentifier(conn)] != nil else { return }
        let all = bytes + (data ?? Data())
        guard all.count <= 16_384, err == nil else {
          self.close(conn)
          return
        }
        guard let boundary = all.range(of: Data("\r\n\r\n".utf8)) else {
          if done || data?.isEmpty != false {
            self.close(conn)
          } else {
            self.receive(conn, bytes: all)
          }
          return
        }
        let header = String(decoding: all[..<boundary.lowerBound], as: UTF8.self)
        let lines = header.components(separatedBy: "\r\n")
        let request = (lines.first ?? "").split(separator: " ")
        let hosts = lines.dropFirst().filter { $0.lowercased().hasPrefix("host:") }
        var fields: [String: String]?
        if !self.accepted, request.count == 3, request[0] == "GET", let port = self.listener.port,
          hosts.count == 1,
          hosts[0].dropFirst(5).trimmingCharacters(in: .whitespaces) == "127.0.0.1:\(port.rawValue)"
        {
          fields = Self.callback(String(request[1]), state: self.state)
        }
        if fields != nil { self.accepted = true }
        let text =
          fields == nil
          ? "This is not the pending sign-in request."
          : "Return to \(RadioIdentity.title) to see the result of sign-in. You can close this tab."
        let status = fields == nil ? "400 Bad Request" : "200 OK"
        let message =
          "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Length: \(text.utf8.count)\r\nConnection: close\r\n\r\n\(text)"
        conn.send(
          content: Data(message.utf8),
          completion: .contentProcessed { _ in
            Task { @MainActor in
              self.close(conn)
              if let fields {
                if fields["error"] != nil {
                  self.finish(
                    .failure(
                      PlayerIssue("ChatGPT sign-in was declined or unavailable. You can try again.")
                    ))
                } else {
                  self.finish(.success(.init(fields: fields, redirect: self.redirect)))
                }
              }
            }
          })
      }
    }
  }
  private func close(_ connection: NWConnection) {
    connections.removeValue(forKey: ObjectIdentifier(connection))
    connection.cancel()
  }
  private func finish(_ result: Swift.Result<Result, Error>) {
    guard let waiting else { return }
    self.waiting = nil
    timeout?.cancel()
    timeout = nil
    listener.stateUpdateHandler = nil
    listener.newConnectionHandler = nil
    listener.cancel()
    for connection in connections.values { connection.cancel() }
    connections.removeAll()
    waiting.resume(with: result)
  }
}
