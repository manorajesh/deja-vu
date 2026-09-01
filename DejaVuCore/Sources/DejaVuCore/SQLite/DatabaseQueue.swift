import Foundation

/// Serialises all access to one connection.
///
/// SQLite connections are not thread-safe and we open them `NOMUTEX`, so this queue is
/// the only thing standing between the capture path, the embedding actor and the
/// maintenance job. Everything that touches the database goes through here.
public final class DatabaseQueue: @unchecked Sendable {
  private let queue: DispatchQueue
  private let connection: SQLiteConnection
  private let queueKey = DispatchSpecificKey<ObjectIdentifier>()
  private let identity: ObjectIdentifier

  public init(connection: SQLiteConnection, label: String = "com.mano.dejavu.db") {
    self.connection = connection
    self.queue = DispatchQueue(label: label, qos: .utility)
    self.identity = ObjectIdentifier(connection)
    queue.setSpecific(key: queueKey, value: identity)
  }

  public convenience init(path: String, key: Data?, readOnly: Bool = false, label: String = "com.mano.dejavu.db") throws {
    try self.init(connection: SQLiteConnection(path: path, key: key, readOnly: readOnly), label: label)
  }

  private var isOnQueue: Bool { DispatchQueue.getSpecific(key: queueKey) == identity }

  /// Runs `body` with exclusive access to the connection. Re-entrant: calling `sync`
  /// from inside `sync` runs inline instead of deadlocking on itself.
  @discardableResult
  public func sync<T>(_ body: (SQLiteConnection) throws -> T) rethrows -> T {
    if isOnQueue {
      return try body(connection)
    }
    return try queue.sync { try body(connection) }
  }

  /// Runs `body` inside a transaction, rolling back if it throws.
  ///
  /// `BEGIN IMMEDIATE` rather than the default deferred begin: it takes the write lock up
  /// front, so a busy database fails fast at the top instead of half-way through a batch.
  /// Nested calls become savepoints so a caller need not know whether it is already inside one.
  @discardableResult
  public func write<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
    try sync { connection in
      if connection.isInTransaction {
        let name = "dejavu_sp_\(UInt32.random(in: 0...UInt32.max))"
        try connection.execute("SAVEPOINT \(quoteIdentifier(name));")
        do {
          let result = try body(connection)
          try connection.execute("RELEASE \(quoteIdentifier(name));")
          return result
        } catch {
          try? connection.execute("ROLLBACK TO \(quoteIdentifier(name));")
          try? connection.execute("RELEASE \(quoteIdentifier(name));")
          throw error
        }
      }

      try connection.execute("BEGIN IMMEDIATE;")
      do {
        let result = try body(connection)
        try connection.execute("COMMIT;")
        return result
      } catch {
        try? connection.execute("ROLLBACK;")
        throw error
      }
    }
  }

  @discardableResult
  public func read<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
    try sync { try body($0) }
  }

  /// Hands the connection to an async caller without holding the queue across a suspension.
  public func writeAsync<T: Sendable>(_ body: @escaping @Sendable (SQLiteConnection) throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      queue.async {
        do {
          continuation.resume(returning: try self.write(body))
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  public func readAsync<T: Sendable>(_ body: @escaping @Sendable (SQLiteConnection) throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      queue.async {
        do {
          continuation.resume(returning: try body(self.connection))
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }
}
