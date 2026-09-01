import Foundation
import Testing
@testable import DejaVuCore

@Suite("SQLite layer")
struct SQLiteLayerTests {
  @Test("round-trips every storage class, including empty and large blobs")
  func valueRoundTrip() throws {
    let dir = TempDirectory()
    let queue = try DatabaseQueue(path: dir.path("t.db"), key: testKey)
    try queue.write { db in
      try db.execute("CREATE TABLE v (i INTEGER, r REAL, t TEXT, b BLOB, n TEXT);")
    }

    let large = Data((0..<200_000).map { UInt8($0 % 251) })
    try queue.write { db in
      try db.run(
        "INSERT INTO v (i, r, t, b, n) VALUES (?, ?, ?, ?, ?);",
        [Int64(-42), 3.5, "héllo ✓", large, nil as String?]
      )
      try db.run("INSERT INTO v (i, r, t, b, n) VALUES (?, ?, ?, ?, ?);", [0, 0.0, "", Data(), nil as String?])
    }

    let rows = try queue.read { try $0.query("SELECT * FROM v ORDER BY rowid;") }
    #expect(rows.count == 2)
    #expect(rows[0].int("i") == -42)
    #expect(rows[0].double("r") == 3.5)
    #expect(rows[0].string("t") == "héllo ✓")
    #expect(rows[0].data("b") == large)
    #expect(rows[0]["n"].isNull)
    // An empty Data must come back as an empty blob, not as NULL.
    #expect(rows[1].data("b") == Data())
    #expect(!rows[1]["b"].isNull)
  }

  @Test("a database written with one key cannot be read with another")
  func encryptionIsEnforced() throws {
    let dir = TempDirectory()
    let path = dir.path("secret.db")
    do {
      let queue = try DatabaseQueue(path: path, key: testKey)
      try queue.write { db in
        try db.execute("CREATE TABLE s (x TEXT);")
        try db.run("INSERT INTO s VALUES (?);", ["classified"])
      }
    }

    // Wrong key: the header will not decrypt, so the open itself fails.
    #expect(throws: SQLiteError.self) {
      _ = try DatabaseQueue(path: path, key: otherKey)
    }
    // No key at all: same failure.
    #expect(throws: SQLiteError.self) {
      _ = try DatabaseQueue(path: path, key: nil)
    }
    // The plaintext must not be sitting in the file.
    let raw = try Data(contentsOf: URL(fileURLWithPath: path))
    #expect(raw.range(of: Data("classified".utf8)) == nil)

    let reopened = try DatabaseQueue(path: path, key: testKey)
    #expect(try reopened.read { try $0.scalar("SELECT x FROM s;").stringValue } == "classified")
  }

  @Test("a throwing transaction leaves no partial writes")
  func transactionRollsBack() throws {
    let dir = TempDirectory()
    let queue = try DatabaseQueue(path: dir.path("t.db"), key: testKey)
    try queue.write { try $0.execute("CREATE TABLE c (x INTEGER);") }

    struct Boom: Error {}
    #expect(throws: Boom.self) {
      try queue.write { db in
        try db.run("INSERT INTO c VALUES (1);")
        throw Boom()
      }
    }
    #expect(try queue.read { try $0.scalar("SELECT count(*) FROM c;").intValue } == 0)
  }

  @Test("a nested write becomes a savepoint and unwinds independently")
  func nestedTransactionUsesSavepoint() throws {
    let dir = TempDirectory()
    let queue = try DatabaseQueue(path: dir.path("t.db"), key: testKey)
    try queue.write { try $0.execute("CREATE TABLE c (x INTEGER);") }

    struct Boom: Error {}
    try queue.write { db in
      try db.run("INSERT INTO c VALUES (1);")
      // Inner failure rolls back only its own work.
      try? queue.write { inner in
        try inner.run("INSERT INTO c VALUES (2);")
        throw Boom()
      }
      try db.run("INSERT INTO c VALUES (3);")
    }

    let values = try queue.read { try $0.query("SELECT x FROM c ORDER BY x;").compactMap { $0.int("x") } }
    #expect(values == [1, 3])
  }

  @Test("migrations run once, in order, and are recorded")
  func migrationsAreIdempotent() throws {
    let dir = TempDirectory()
    let path = dir.path("m.db")
    var migrator = Migrator()
    migrator.register("001-create") { try $0.execute("CREATE TABLE m (x INTEGER);") }
    migrator.register("002-add-column") { try $0.execute("ALTER TABLE m ADD COLUMN y TEXT;") }

    let queue = try DatabaseQueue(path: path, key: testKey)
    #expect(try migrator.migrate(queue) == ["001-create", "002-add-column"])
    // Second run is a no-op; re-running 001 would throw "table already exists".
    #expect(try migrator.migrate(queue).isEmpty)
    #expect(try migrator.appliedIdentifiers(queue) == ["001-create", "002-add-column"])
  }

  @Test("a failing migration is not recorded, so it is retried next launch")
  func failedMigrationIsNotRecorded() throws {
    let dir = TempDirectory()
    let queue = try DatabaseQueue(path: dir.path("m.db"), key: testKey)
    var migrator = Migrator()
    migrator.register("001-ok") { try $0.execute("CREATE TABLE m (x INTEGER);") }
    migrator.register("002-bad") { try $0.execute("THIS IS NOT SQL;") }

    #expect(throws: SQLiteError.self) { try migrator.migrate(queue) }
    #expect(try migrator.appliedIdentifiers(queue) == ["001-ok"])
  }

  @Test("an attached database carries its own key")
  func attachedDatabaseIsSeparatelyEncrypted() throws {
    let dir = TempDirectory()
    let blobsPath = dir.path("blobs.sqlite")
    let queue = try DatabaseQueue(path: dir.path("main.db"), key: testKey)
    try queue.write { db in
      try db.attach(path: blobsPath, as: "blobs", key: otherKey)
      try db.execute("CREATE TABLE blobs.b (id INTEGER PRIMARY KEY, bytes BLOB);")
      try db.run("INSERT INTO blobs.b (bytes) VALUES (?);", [Data("payload".utf8)])
    }
    #expect(try queue.read { try $0.scalar("SELECT count(*) FROM blobs.b;").intValue } == 1)

    // The blob file is a real, separately-keyed database on disk.
    #expect(throws: SQLiteError.self) { _ = try DatabaseQueue(path: blobsPath, key: testKey) }
    let direct = try DatabaseQueue(path: blobsPath, key: otherKey)
    #expect(try direct.read { try $0.scalar("SELECT count(*) FROM b;").intValue } == 1)
  }

  @Test("archive pragmas are actually in force")
  func archivePragmas() throws {
    let dir = TempDirectory()
    let connection = try SQLiteConnection(path: dir.path("p.db"), key: testKey)
    try connection.configureForArchive()
    #expect(try connection.scalar("PRAGMA journal_mode;").stringValue == "wal")
    #expect(try connection.scalar("PRAGMA auto_vacuum;").intValue == 2)     // 2 == incremental
    #expect(try connection.scalar("PRAGMA secure_delete;").intValue == 1)
    #expect(try connection.scalar("PRAGMA foreign_keys;").intValue == 1)
  }
}
