import Foundation

/// The official Claude Platform CLI owns the browser flow and refreshes its
/// workspace token. Give radio a private CLI configuration and a fixed profile.
enum ConsoleLogin {
  private static var config: URL {
    LocalAccounts.directory.appendingPathComponent("claude-console", isDirectory: true)
  }
  static var hasProfile: Bool {
    FileManager.default.fileExists(
      atPath: config.appendingPathComponent("credentials/radio.json").path)
  }
  static var executable: URL? {
    let home = FileManager.default.homeDirectoryForCurrentUser
    return [
      URL(fileURLWithPath: "/opt/homebrew/bin/ant"), URL(fileURLWithPath: "/usr/local/bin/ant"),
      home.appendingPathComponent(".local/bin/ant"), home.appendingPathComponent("go/bin/ant"),
    ].first {
      FileManager.default.isExecutableFile(atPath: $0.path)
    }
  }
  static func signIn() async throws {
    _ = try await run(["login"])
    _ = try await token()
  }
  static func token() async throws -> String {
    let token = try await run(["print-credentials", "--access-token"])
    guard !token.isEmpty, token.utf8.count < 65_536, !token.contains(where: \.isWhitespace) else {
      throw PlayerIssue("Reconnect Claude Console in Settings.")
    }
    return token
  }
  static func signOut() async throws { _ = try await run(["logout"]) }

  static func run(
    _ args: [String], executable: URL? = ConsoleLogin.executable,
    config: URL = ConsoleLogin.config
  ) async throws -> String {
    guard let executable else {
      throw PlayerIssue(
        "Install Anthropic’s ant CLI with brew install anthropics/tap/ant, then try again.")
    }
    try LocalAccounts.privateDirectory(config)
    let process = Process()
    process.executableURL = executable
    process.arguments = ["auth"] + args + ["--profile", "radio"]
    let ambient = ProcessInfo.processInfo.environment
    process.environment = [
      "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
      "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
      "TMPDIR": FileManager.default.temporaryDirectory.path,
      "LANG": ambient["LANG"] ?? "en_US.UTF-8",
      "ANTHROPIC_CONFIG_DIR": config.path,
    ]
    process.standardInput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    let pipe = Pipe()
    let capture = args.first == "print-credentials"
    process.standardOutput = capture ? pipe.fileHandleForWriting : FileHandle.nullDevice
    // A short-lived helper can exit before the task reading its output runs.
    // Install the observer before launch and buffer that exit for the reader.
    let (exits, observer) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
    process.terminationHandler = { task in
      observer.yield(task.terminationStatus)
      observer.finish()
    }
    try Task.checkCancellation()
    try process.run()
    try pipe.fileHandleForWriting.close()
    return try await withTaskCancellationHandler {
      try await withThrowingTaskGroup(of: String.self) { group in
        group.addTask {
          let bytes = capture ? try pipe.fileHandleForReading.readToEnd() ?? Data() : Data()
          var iterator = exits.makeAsyncIterator()
          let status = await iterator.next()
          try Task.checkCancellation()
          guard status == 0 else {
            throw PlayerIssue(
              "Claude Console access failed. Connect your workspace in Settings and approve access in the browser."
            )
          }
          return String(decoding: bytes, as: UTF8.self).trimmingCharacters(
            in: .whitespacesAndNewlines)
        }
        group.addTask {
          try await Task.sleep(for: .seconds(capture ? 40 : 180))
          if process.isRunning { process.terminate() }
          throw PlayerIssue("Claude Console sign-in timed out.")
        }
        defer { group.cancelAll() }
        return try await group.next()!
      }
    } onCancel: {
      if process.isRunning { process.terminate() }
    }
  }
}
