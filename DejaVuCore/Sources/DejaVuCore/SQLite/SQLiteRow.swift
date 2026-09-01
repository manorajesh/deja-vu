import Foundation

/// One result row, addressable by column name or ordinal.
///
/// Column names are shared across every row of a result set rather than copied per row,
/// which matters when a backfill walks a hundred thousand clips.
public struct SQLiteRow: Sendable {
  public let columns: [String]
  public let values: [SQLiteValue]
  private let indexByName: [String: Int]

  init(columns: [String], indexByName: [String: Int], values: [SQLiteValue]) {
    self.columns = columns
    self.indexByName = indexByName
    self.values = values
  }

  public subscript(index: Int) -> SQLiteValue {
    guard index >= 0, index < values.count else { return .null }
    return values[index]
  }

  public subscript(name: String) -> SQLiteValue {
    guard let index = indexByName[name] else { return .null }
    return values[index]
  }

  public func int(_ name: String) -> Int64? { self[name].intValue }
  public func double(_ name: String) -> Double? { self[name].doubleValue }
  public func string(_ name: String) -> String? { self[name].stringValue }
  public func data(_ name: String) -> Data? { self[name].dataValue }
  public func bool(_ name: String) -> Bool? { self[name].boolValue }
  public func date(_ name: String) -> Date? { self[name].dateValue }
}
