import Foundation
import SQLCipher

/// A single SQLCipher connection.
///
/// Deliberately not thread-safe: `DatabaseQueue` owns one of these and serialises every
/// use. Keeping the connection itself dumb makes the ordering rules that SQLCipher cares
/// about — notably "key before anything else" — easy to see in one place.
public final class SQLiteConnection {
  let handle: OpaquePointer
  public let path: String

  private var statementCache: [String: SQLiteStatement] = [:]

  /// - Parameters:
  ///   - key: raw 32-byte key. Passed as a raw hex key so SQLCipher skips PBKDF2 entirely;
  ///     the key already comes from the system RNG, so stretching it buys nothing and
  ///     costs a noticeable delay on every open. `nil` opens the database unencrypted,
  ///     which is only used for plaintext export and for reading a foreign database.
  public init(path: String, key: Data?, readOnly: Bool = false) throws {
    var handle: OpaquePointer?
    let flags = readOnly
      ? SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
      : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
    let code = sqlite3_open_v2(path, &handle, flags, nil)
    guard code == SQLITE_OK, let handle else {
      if let handle { sqlite3_close_v2(handle) }
      throw SQLiteError(code: code, message: "cannot open database at \(path)")
    }
    self.handle = handle
    self.path = path

    do {
      // The key has to be applied before any other statement touches the file, otherwise
      // SQLite reads the (encrypted) header as plaintext and reports NOTADB.
      if let key {
        try applyKey(key)
      }
      // Read the schema on every open, keyed or not. sqlite3_open_v2 only creates a file
      // handle — it does not decrypt anything — so without this an encrypted database
      // opened with the wrong key, or with no key at all, appears to open cleanly and
      // fails much later at the first real query.
      try execute("SELECT count(*) FROM sqlite_schema;")
    } catch {
      sqlite3_close_v2(handle)
      throw error
    }

    sqlite3_busy_timeout(handle, 5_000)
  }

  deinit {
    statementCache.removeAll()
    sqlite3_close_v2(handle)
  }

  private func applyKey(_ key: Data) throws {
    let hex = key.map { String(format: "%02x", $0) }.joined()
    // x'...' is SQLCipher's raw-key form: exactly 32 bytes, no key derivation.
    try execute("PRAGMA key = \"x'\(hex)'\";")
  }

  /// Applies the pragmas the archive relies on. Order matters:
  /// `auto_vacuum` only takes effect on a database that has no tables yet, so this must
  /// run before any migration.
  func configureForArchive() throws {
    // Incremental rather than full: a full VACUUM of a large encrypted database rewrites
    // every page and is far too expensive to run on a maintenance pass.
    try execute("PRAGMA auto_vacuum = INCREMENTAL;")
    try execute("PRAGMA journal_mode = WAL;")
    try execute("PRAGMA synchronous = NORMAL;")
    try execute("PRAGMA foreign_keys = ON;")
    // Zero freed pages instead of leaving old content readable in the file.
    try execute("PRAGMA secure_delete = ON;")
    try execute("PRAGMA temp_store = MEMORY;")
  }

  /// Runs one or more statements. Not for use with bindings.
  public func execute(_ sql: String) throws {
    var errorMessage: UnsafeMutablePointer<CChar>?
    let code = sqlite3_exec(handle, sql, nil, nil, &errorMessage)
    guard code == SQLITE_OK else {
      let message = errorMessage.map { String(cString: $0) } ?? "unknown error"
      sqlite3_free(errorMessage)
      throw SQLiteError(code: code, message: message, sql: sql)
    }
  }

  public func prepare(_ sql: String) throws -> SQLiteStatement {
    try SQLiteStatement(connection: self, sql: sql)
  }

  /// A statement reused across calls. Worth it for the per-clip writes in a backfill,
  /// where re-preparing dominates.
  public func cachedStatement(_ sql: String) throws -> SQLiteStatement {
    if let cached = statementCache[sql] {
      cached.reset()
      return cached
    }
    let statement = try prepare(sql)
    statementCache[sql] = statement
    return statement
  }

  @discardableResult
  public func run(_ sql: String, _ bindings: [SQLiteBindable?] = []) throws -> Int {
    let statement = try cachedStatement(sql)
    try statement.bind(bindings)
    try statement.run()
    return Int(sqlite3_changes(handle))
  }

  public func query(_ sql: String, _ bindings: [SQLiteBindable?] = []) throws -> [SQLiteRow] {
    var rows: [SQLiteRow] = []
    try queryEach(sql, bindings) { rows.append($0) }
    return rows
  }

  public func queryEach(_ sql: String, _ bindings: [SQLiteBindable?] = [], _ body: (SQLiteRow) throws -> Void) throws {
    let statement = try cachedStatement(sql)
    try statement.bind(bindings)
    try statement.forEachRow(body)
  }

  public func queryOne(_ sql: String, _ bindings: [SQLiteBindable?] = []) throws -> SQLiteRow? {
    var result: SQLiteRow?
    let statement = try cachedStatement(sql)
    try statement.bind(bindings)
    defer { statement.reset() }
    if try statement.step() {
      result = statement.currentRow()
    }
    return result
  }

  public func scalar(_ sql: String, _ bindings: [SQLiteBindable?] = []) throws -> SQLiteValue {
    try queryOne(sql, bindings)?[0] ?? .null
  }

  public var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(handle) }
  public var changes: Int { Int(sqlite3_changes(handle)) }
  public var isInTransaction: Bool { sqlite3_get_autocommit(handle) == 0 }

  /// Attaches a second database file under `schema`, with its own key.
  ///
  /// Blobs live in their own attached database so the main one stays small: pruning
  /// blobs then neither locks nor bloats the database the popup and the graph read from.
  public func attach(path: String, as schema: String, key: Data?) throws {
    let statement = try prepare("ATTACH DATABASE ? AS \(quoteIdentifier(schema)) KEY ?;")
    let keyValue: SQLiteValue = key.map { .text("x'\($0.map { byte in String(format: "%02x", byte) }.joined())'") } ?? .text("")
    try statement.bind([SQLiteValue.text(path), keyValue])
    try statement.run()
  }

  /// Truncating the WAL is what actually removes the pre-delete page images from disk;
  /// without it a deleted clip's old pages survive in the -wal file.
  public func checkpointTruncating(schema: String? = nil) throws {
    let target = schema.map { quoteIdentifier($0) } ?? ""
    try execute("PRAGMA \(target.isEmpty ? "" : target + ".")wal_checkpoint(TRUNCATE);")
  }

  public func incrementalVacuum(pages: Int? = nil, schema: String? = nil) throws {
    let prefix = schema.map { quoteIdentifier($0) + "." } ?? ""
    if let pages {
      try execute("PRAGMA \(prefix)incremental_vacuum(\(pages));")
    } else {
      try execute("PRAGMA \(prefix)incremental_vacuum;")
    }
  }
}

/// Identifiers cannot be bound as parameters, so anywhere one is interpolated it goes
/// through here rather than straight into the SQL string.
func quoteIdentifier(_ identifier: String) -> String {
  "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
}
