import Foundation
import SQLCipher

/// SQLite wants to be told that a text/blob binding outlives the call; it does not.
/// `SQLITE_TRANSIENT` makes it take its own copy.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A prepared statement. Not thread-safe on its own — every use is funnelled through
/// `DatabaseQueue`, which is what actually provides serialisation.
public final class SQLiteStatement {
  let handle: OpaquePointer
  private unowned let connection: SQLiteConnection
  let sql: String
  private lazy var columnNames: [String] = {
    (0..<Int(sqlite3_column_count(handle))).map {
      sqlite3_column_name(handle, Int32($0)).map(String.init(cString:)) ?? ""
    }
  }()
  private lazy var indexByName: [String: Int] = {
    var map: [String: Int] = [:]
    for (index, name) in columnNames.enumerated() where map[name] == nil {
      map[name] = index
    }
    return map
  }()

  init(connection: SQLiteConnection, sql: String) throws {
    var statement: OpaquePointer?
    let code = sqlite3_prepare_v2(connection.handle, sql, -1, &statement, nil)
    guard code == SQLITE_OK, let statement else {
      throw SQLiteError(handle: connection.handle, code: code, sql: sql)
    }
    self.handle = statement
    self.connection = connection
    self.sql = sql
  }

  deinit { sqlite3_finalize(handle) }

  @discardableResult
  public func bind(_ bindings: [SQLiteBindable?]) throws -> SQLiteStatement {
    sqlite3_clear_bindings(handle)
    for (offset, binding) in bindings.enumerated() {
      let index = Int32(offset + 1)
      let code: Int32
      switch binding?.sqliteValue ?? .null {
      case .null:
        code = sqlite3_bind_null(handle, index)
      case .integer(let value):
        code = sqlite3_bind_int64(handle, index, value)
      case .real(let value):
        code = sqlite3_bind_double(handle, index, value)
      case .text(let value):
        code = sqlite3_bind_text(handle, index, value, -1, SQLITE_TRANSIENT)
      case .blob(let value):
        // An empty Data has no base address; bind a zero-length blob explicitly rather
        // than letting withUnsafeBytes hand SQLite a null pointer (which binds NULL).
        if value.isEmpty {
          code = sqlite3_bind_zeroblob(handle, index, 0)
        } else {
          code = value.withUnsafeBytes { buffer in
            sqlite3_bind_blob64(handle, index, buffer.baseAddress, sqlite3_uint64(buffer.count), SQLITE_TRANSIENT)
          }
        }
      }
      try checkOK(code, connection.handle, sql: sql)
    }
    return self
  }

  /// Steps once. Returns true if a row is available.
  public func step() throws -> Bool {
    let code = sqlite3_step(handle)
    switch code {
    case SQLITE_ROW: return true
    case SQLITE_DONE: return false
    default: throw SQLiteError(handle: connection.handle, code: code, sql: sql)
    }
  }

  public func currentRow() -> SQLiteRow {
    let values = (0..<columnNames.count).map { columnValue(at: Int32($0)) }
    return SQLiteRow(columns: columnNames, indexByName: indexByName, values: values)
  }

  private func columnValue(at index: Int32) -> SQLiteValue {
    switch sqlite3_column_type(handle, index) {
    case SQLITE_INTEGER:
      return .integer(sqlite3_column_int64(handle, index))
    case SQLITE_FLOAT:
      return .real(sqlite3_column_double(handle, index))
    case SQLITE_TEXT:
      guard let text = sqlite3_column_text(handle, index) else { return .null }
      return .text(String(cString: text))
    case SQLITE_BLOB:
      let count = Int(sqlite3_column_bytes(handle, index))
      guard count > 0, let bytes = sqlite3_column_blob(handle, index) else { return .blob(Data()) }
      return .blob(Data(bytes: bytes, count: count))
    default:
      return .null
    }
  }

  public func reset() {
    sqlite3_reset(handle)
    sqlite3_clear_bindings(handle)
  }

  /// Runs a statement expected to produce no rows.
  public func run() throws {
    defer { reset() }
    while try step() {}
  }

  /// Steps the statement to exhaustion, handing each row to `body`.
  ///
  /// Rows are streamed rather than accumulated so that a full-archive scan does not
  /// need to fit in memory.
  public func forEachRow(_ body: (SQLiteRow) throws -> Void) throws {
    defer { reset() }
    while try step() {
      try body(currentRow())
    }
  }
}
