import Foundation

/// The five storage classes SQLite actually has. Everything we persist is lowered to one of these.
public enum SQLiteValue: Equatable, Sendable {
  case null
  case integer(Int64)
  case real(Double)
  case text(String)
  case blob(Data)

  public var intValue: Int64? {
    switch self {
    case .integer(let value): return value
    case .real(let value): return Int64(value)
    case .text(let value): return Int64(value)
    default: return nil
    }
  }

  public var doubleValue: Double? {
    switch self {
    case .real(let value): return value
    case .integer(let value): return Double(value)
    case .text(let value): return Double(value)
    default: return nil
    }
  }

  public var stringValue: String? {
    switch self {
    case .text(let value): return value
    case .integer(let value): return String(value)
    case .real(let value): return String(value)
    default: return nil
    }
  }

  public var dataValue: Data? {
    switch self {
    case .blob(let value): return value
    case .text(let value): return value.data(using: .utf8)
    default: return nil
    }
  }

  public var boolValue: Bool? { intValue.map { $0 != 0 } }

  /// Dates are stored as a Unix epoch double throughout the schema, never as text,
  /// so that range queries and the graph's date slider are plain numeric comparisons.
  public var dateValue: Date? { doubleValue.map { Date(timeIntervalSince1970: $0) } }

  public var isNull: Bool { self == .null }
}

/// Anything that can be bound to a statement parameter.
public protocol SQLiteBindable {
  var sqliteValue: SQLiteValue { get }
}

extension SQLiteValue: SQLiteBindable {
  public var sqliteValue: SQLiteValue { self }
}
extension Int: SQLiteBindable {
  public var sqliteValue: SQLiteValue { .integer(Int64(self)) }
}
extension Int64: SQLiteBindable {
  public var sqliteValue: SQLiteValue { .integer(self) }
}
extension Int32: SQLiteBindable {
  public var sqliteValue: SQLiteValue { .integer(Int64(self)) }
}
extension Double: SQLiteBindable {
  public var sqliteValue: SQLiteValue { .real(self) }
}
extension Float: SQLiteBindable {
  public var sqliteValue: SQLiteValue { .real(Double(self)) }
}
extension Bool: SQLiteBindable {
  public var sqliteValue: SQLiteValue { .integer(self ? 1 : 0) }
}
extension String: SQLiteBindable {
  public var sqliteValue: SQLiteValue { .text(self) }
}
extension Data: SQLiteBindable {
  public var sqliteValue: SQLiteValue { .blob(self) }
}
extension Date: SQLiteBindable {
  public var sqliteValue: SQLiteValue { .real(timeIntervalSince1970) }
}
extension UUID: SQLiteBindable {
  public var sqliteValue: SQLiteValue { .text(uuidString) }
}
extension Optional: SQLiteBindable where Wrapped: SQLiteBindable {
  public var sqliteValue: SQLiteValue { self?.sqliteValue ?? .null }
}
