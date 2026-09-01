import Foundation

/// Explicit, named, ordered migrations, recorded in a table rather than in
/// `PRAGMA user_version`.
///
/// A table costs one row per migration and buys the thing `user_version` cannot give:
/// when a database from an older build shows up, the log says exactly which steps ran and
/// when. Migrations are append-only — never edit one that has shipped.
public struct Migration {
  public let identifier: String
  public let migrate: (SQLiteConnection) throws -> Void

  public init(_ identifier: String, _ migrate: @escaping (SQLiteConnection) throws -> Void) {
    self.identifier = identifier
    self.migrate = migrate
  }
}

public struct Migrator {
  private var migrations: [Migration] = []

  public init() {}

  public mutating func register(_ identifier: String, _ migrate: @escaping (SQLiteConnection) throws -> Void) {
    precondition(
      !migrations.contains { $0.identifier == identifier },
      "duplicate migration identifier: \(identifier)"
    )
    migrations.append(Migration(identifier, migrate))
  }

  public var registeredIdentifiers: [String] { migrations.map(\.identifier) }

  /// Applies every migration that has not run yet, each in its own transaction so a
  /// failure half-way leaves the database at the last complete step rather than in between.
  @discardableResult
  public func migrate(_ queue: DatabaseQueue) throws -> [String] {
    try queue.write { connection in
      try connection.execute("""
        CREATE TABLE IF NOT EXISTS schema_migrations (
          identifier TEXT PRIMARY KEY,
          applied_at REAL NOT NULL
        );
        """)
    }

    let applied = Set(
      try queue.read { connection in
        try connection.query("SELECT identifier FROM schema_migrations;").compactMap { $0.string("identifier") }
      }
    )

    var ran: [String] = []
    for migration in migrations where !applied.contains(migration.identifier) {
      try queue.write { connection in
        try migration.migrate(connection)
        try connection.run(
          "INSERT INTO schema_migrations (identifier, applied_at) VALUES (?, ?);",
          [migration.identifier, Date()]
        )
      }
      ran.append(migration.identifier)
    }
    return ran
  }

  public func appliedIdentifiers(_ queue: DatabaseQueue) throws -> [String] {
    try queue.read { connection in
      try connection
        .query("SELECT identifier FROM schema_migrations ORDER BY applied_at, identifier;")
        .compactMap { $0.string("identifier") }
    }
  }
}
