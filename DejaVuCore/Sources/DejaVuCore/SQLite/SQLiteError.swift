import Foundation
import SQLCipher

/// An error surfaced by SQLite itself, carrying enough context to be actionable in a log.
public struct SQLiteError: Error, CustomStringConvertible {
  public let code: Int32
  public let message: String
  /// The statement being prepared or run, when the failure can be attributed to one.
  public let sql: String?

  public init(code: Int32, message: String, sql: String? = nil) {
    self.code = code
    self.message = message
    self.sql = sql
  }

  init(handle: OpaquePointer?, code: Int32, sql: String? = nil) {
    self.code = code
    self.message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
    self.sql = sql
  }

  public var description: String {
    if let sql {
      return "SQLite error \(code): \(message) — while running: \(sql)"
    }
    return "SQLite error \(code): \(message)"
  }

  /// `SQLITE_NOTADB` is what a wrong or missing SQLCipher key looks like from the outside:
  /// the header fails to decrypt, so the file does not read as a database at all.
  public var isNotADatabase: Bool { code == SQLITE_NOTADB }
}

@inline(__always)
func checkOK(_ code: Int32, _ handle: OpaquePointer?, sql: String? = nil) throws {
  guard code == SQLITE_OK else {
    throw SQLiteError(handle: handle, code: code, sql: sql)
  }
}
