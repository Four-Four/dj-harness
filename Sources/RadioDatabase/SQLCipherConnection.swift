import Foundation
import FourFourSQLCipher

/// An independent, read-only desktop Rekordbox 6/7 reader. The bundled engine
/// uses CommonCrypto; no code is loaded from Rekordbox or a temporary directory.
/// Confined to one background library load, never shared between tasks.
package final class SQLCipherConnection {
  private var database: OpaquePointer?
  private(set) var cipherVersion = ""
  private let queryTimeLimit: TimeInterval

  package init(
    databaseURL: URL, key: String,
    queryTimeLimit: TimeInterval = 15
  ) throws {
    guard !key.isEmpty, key.utf8.count <= 4096, !key.utf8.contains(0) else {
      throw RekordboxLibraryError.database("Enter a valid database key in Library settings.")
    }
    self.queryTimeLimit = queryTimeLimit.isFinite ? min(max(queryTimeLimit, 0.001), 30) : 15
    guard databaseURL.isFileURL else {
      throw RekordboxLibraryError.database("expected a local database file")
    }
    do {
      // A filesystem path (not a URI) also handles %, ? and # literally.
      // READONLY never creates a missing database. No immutable fallback:
      // the live WAL and SQLite's shared locking must remain authoritative.
      let status = ff_sqlite3_open_v2(
        databaseURL.path, &database,
        SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
      guard status == SQLITE_OK else { throw failure("read-only open failed") }
      _ = ff_sqlite3_busy_timeout(database, 1_500)
      _ = ff_sqlite3_limit(database, SQLITE_LIMIT_LENGTH, 4 * 1_024 * 1_024)
      _ = ff_sqlite3_limit(database, SQLITE_LIMIT_SQL_LENGTH, 1_024 * 1_024)
      _ = ff_sqlite3_limit(database, SQLITE_LIMIT_COLUMN, 256)
      let keyed = key.withCString { ff_sqlite3_key(database, $0, Int32(key.utf8.count)) }
      guard keyed == SQLITE_OK else { throw failure("could not unlock the database") }
      // Explicit v4 parameters must precede the first encrypted page read.
      // Never migrate, rekey or change persistent journal settings.
      try configure("PRAGMA cipher_compatibility = 4")
      try configure("PRAGMA query_only = ON")
      try configure("PRAGMA trusted_schema = OFF")
      cipherVersion = try rows("PRAGMA cipher_version").first?.first ?? ""
      guard !cipherVersion.isEmpty else { throw failure("encrypted reader unavailable") }
      try configure("BEGIN DEFERRED")
      _ = try rows("SELECT count(*) FROM sqlite_master")
      // Hold one consistent snapshot across tracks, cues and playlists.
      // Close releases it; there is never a write transaction or checkpoint.
      guard ff_sqlite3_db_readonly(database, "main") == 1 else {
        throw failure("database is not read-only")
      }
      ff_sqlite3_set_authorizer(
        database,
        { _, action, first, second, _, _ in
          switch action {
          case SQLITE_SELECT, SQLITE_READ, SQLITE_RECURSIVE:
            return SQLITE_OK
          case SQLITE_FUNCTION:
            let name = second.map { String(cString: $0).lowercased() } ?? ""
            return ["load_extension", "sqlcipher_export", "writefile", "readfile"].contains(name)
              ? SQLITE_DENY : SQLITE_OK
          case SQLITE_PRAGMA:
            let name = first.map { String(cString: $0).lowercased() } ?? ""
            return ["table_info", "table_xinfo"].contains(name) ? SQLITE_OK : SQLITE_DENY
          default:
            return SQLITE_DENY
          }
        }, nil)
    } catch {
      if let database { _ = ff_sqlite3_close_v2(database) }
      database = nil
      throw error
    }
  }

  deinit {
    if let database { _ = ff_sqlite3_close_v2(database) }
  }

  private func configure(_ query: String) throws {
    guard ff_sqlite3_exec(database, query, nil, nil, nil) == SQLITE_OK else {
      throw failure("reader configuration failed")
    }
  }

  package func rows(_ query: String) throws -> [[String]] {
    try Task.checkCancellation()
    // Row limits cannot stop a hostile view/aggregate that never produces
    // its first row. Bound VM work, including preparation, and cancellation
    // inside long-running steps without changing the database.
    let budget = QueryBudget(seconds: queryTimeLimit)
    ff_sqlite3_progress_handler(
      database, 1_000,
      { context in
        guard let context else { return 1 }
        return Unmanaged<QueryBudget>.fromOpaque(context).takeUnretainedValue().shouldInterrupt
          ? 1 : 0
      }, Unmanaged.passUnretained(budget).toOpaque())
    defer {
      ff_sqlite3_progress_handler(database, 0, nil, nil)
      withExtendedLifetime(budget) {}
    }
    var statement: OpaquePointer?
    defer { _ = ff_sqlite3_finalize(statement) }
    let status = query.withCString { sql -> Int32 in
      var tail: UnsafePointer<CChar>?
      let result = ff_sqlite3_prepare_v2(database, sql, -1, &statement, &tail)
      if result == SQLITE_OK, let tail,
        !String(cString: tail).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        return SQLITE_MISUSE
      }
      return result
    }
    guard status == SQLITE_OK, statement != nil else { throw failure("query preparation failed") }
    guard ff_sqlite3_stmt_readonly(statement) == 1 else {
      throw failure("only read-only queries are allowed")
    }
    let count = Int(ff_sqlite3_column_count(statement))
    var output: [[String]] = []
    var resultBytes = 0
    while true {
      if output.count.isMultiple(of: 512) { try Task.checkCancellation() }
      let step = ff_sqlite3_step(statement)
      if step == SQLITE_DONE { break }
      guard step == SQLITE_ROW else {
        try Task.checkCancellation()
        throw failure(
          step == SQLITE_INTERRUPT ? "library query exceeded its time limit" : "query failed")
      }
      guard output.count < 500_000 else { throw failure("query exceeded the row safety limit") }
      var row: [String] = []
      row.reserveCapacity(count)
      for column in 0..<count {
        let text = ff_sqlite3_column_text(statement, Int32(column))
        let bytes = Int(ff_sqlite3_column_bytes(statement, Int32(column)))
        guard bytes >= 0, bytes <= 4 * 1_024 * 1_024,
          resultBytes <= 256 * 1_024 * 1_024 - bytes
        else {
          throw failure("query exceeded the data safety limit")
        }
        resultBytes += bytes
        row.append(
          text.map { String(decoding: UnsafeBufferPointer(start: $0, count: bytes), as: UTF8.self) }
            ?? "")
      }
      output.append(row)
    }
    return output
  }

  private final class QueryBudget {
    let deadline: TimeInterval
    init(seconds: TimeInterval) { deadline = ProcessInfo.processInfo.systemUptime + seconds }
    var shouldInterrupt: Bool {
      Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline
    }
  }

  private func failure(_ context: String) -> RekordboxLibraryError {
    let detail =
      ff_sqlite3_errmsg(database).map { String(cString: $0) } ?? "unknown SQLCipher error"
    return .database("\(context): \(detail)")
  }
}

enum RekordboxLibraryError: LocalizedError {
  case database(String)
  var errorDescription: String? {
    switch self {
    case .database(let message): return "Rekordbox: " + message
    }
  }
}
