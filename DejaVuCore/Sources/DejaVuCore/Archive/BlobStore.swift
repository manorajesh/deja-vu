import Foundation

/// Content-addressed, reference-counted, individually-encrypted blob storage.
///
/// Large payloads — images above all — live here rather than in `clips`, in a separate
/// attached database file. That keeps the database the popup and the graph read from small
/// and fast, and means pruning blobs neither locks nor bloats it.
///
/// Blobs are addressed by the SHA-256 of their *plaintext*, so the same screenshot copied
/// five times is stored once and shared by five clips. That is exactly why a blob cannot be
/// sealed under any single clip's key: it gets its own. A clip's delete releases its
/// references, and a blob is shredded when the last one goes.
public enum BlobStore {
  private static var table: String { "\(quoteIdentifier(ArchiveSchema.blobSchema)).blob_store" }

  /// Stores `data`, or joins an existing identical blob, and returns its digest.
  /// Always increments the reference count — every caller must pair this with `release`.
  @discardableResult
  public static func retain(_ data: Data, in db: SQLiteConnection) throws -> Data {
    let digest = ContentCipher.digest(data)

    if let existing = try db.queryOne("SELECT refcount FROM \(table) WHERE digest = ?;", [digest]) {
      // A previously unreferenced blob that has not been pruned yet can be revived, but
      // only if its key is still there. If it was shredded, write it afresh.
      let hasKey = try db.scalar("SELECT content_key IS NOT NULL FROM \(table) WHERE digest = ?;", [digest]).boolValue ?? false
      if hasKey {
        _ = existing
        try db.run("UPDATE \(table) SET refcount = refcount + 1 WHERE digest = ?;", [digest])
        return digest
      }
      try db.run("DELETE FROM \(table) WHERE digest = ?;", [digest])
    }

    let (payload, algorithm) = Compressor.compress(data)
    let key = Data.randomKey()
    let sealed = try ContentCipher.seal(payload, with: key)
    try db.run(
      """
      INSERT INTO \(table) (digest, content_key, bytes, byte_count, compression, refcount, created_at)
      VALUES (?, ?, ?, ?, ?, 1, ?);
      """,
      [digest, key, sealed, Int64(data.count), algorithm.rawValue, Date()]
    )
    return digest
  }

  /// Adds a reference to a blob that is already stored.
  public static func addReference(to digest: Data, in db: SQLiteConnection) throws {
    try db.run("UPDATE \(table) SET refcount = refcount + 1 WHERE digest = ?;", [digest])
  }

  public static func load(_ digest: Data, in db: SQLiteConnection) throws -> Data? {
    guard let row = try db.queryOne(
      "SELECT content_key, bytes, compression FROM \(table) WHERE digest = ?;",
      [digest]
    ) else {
      return nil
    }
    guard let key = row.data("content_key") else {
      // The blob was shredded while a reference still pointed at it. Report it honestly
      // rather than returning empty data that would look like a successful read.
      throw ContentCipherError.keyDestroyed
    }
    guard let bytes = row.data("bytes") else { return nil }
    let algorithm = CompressionAlgorithm(rawValue: Int(row.int("compression") ?? 0)) ?? .none
    return try Compressor.decompress(ContentCipher.open(bytes, with: key), algorithm: algorithm)
  }

  /// Drops one reference. When the last one goes the blob is shredded immediately:
  /// its key is overwritten in place, then the row is deleted.
  public static func release(_ digest: Data, in db: SQLiteConnection) throws {
    try db.run("UPDATE \(table) SET refcount = refcount - 1 WHERE digest = ?;", [digest])
    let remaining = try db.scalar("SELECT refcount FROM \(table) WHERE digest = ?;", [digest]).intValue
    guard let remaining, remaining <= 0 else { return }
    try shred(digest, in: db)
  }

  /// Destroys a blob's key and row. The ciphertext may survive in freed pages, the WAL, or
  /// an old backup — none of which matters once the key is gone.
  static func shred(_ digest: Data, in db: SQLiteConnection) throws {
    // Overwrite the key before deleting, so the 32 bytes that matter are replaced in place
    // rather than merely unlinked.
    try db.run("UPDATE \(table) SET content_key = ? WHERE digest = ?;", [Data.randomKey(), digest])
    try db.run("UPDATE \(table) SET content_key = NULL WHERE digest = ?;", [digest])
    try db.run("DELETE FROM \(table) WHERE digest = ?;", [digest])
  }

  /// Sweeps blobs left unreferenced by an interrupted delete. Reference counting handles
  /// the normal path; this exists because a crash between two statements should not leak
  /// content forever.
  @discardableResult
  public static func pruneUnreferenced(in db: SQLiteConnection, limit: Int = 512) throws -> Int {
    let digests = try db
      .query("SELECT digest FROM \(table) WHERE refcount <= 0 LIMIT ?;", [limit])
      .compactMap { $0.data("digest") }
    for digest in digests {
      try shred(digest, in: db)
    }
    return digests.count
  }

  public static func referenceCount(_ digest: Data, in db: SQLiteConnection) throws -> Int {
    Int(try db.scalar("SELECT refcount FROM \(table) WHERE digest = ?;", [digest]).intValue ?? 0)
  }

  public static func totalBytes(in db: SQLiteConnection) throws -> Int64 {
    try db.scalar("SELECT COALESCE(SUM(byte_count), 0) FROM \(table);").intValue ?? 0
  }

  public static func count(in db: SQLiteConnection) throws -> Int {
    Int(try db.scalar("SELECT COUNT(*) FROM \(table);").intValue ?? 0)
  }
}
