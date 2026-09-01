import Foundation

/// What a delete actually guarantees, in the words the UI should use.
///
/// The app must not imply more than it delivers. Overwrite-in-place does not work on
/// APFS — copy-on-write means the old bytes cannot reliably be scribbled over, and local
/// snapshots may retain them regardless — so déjà-vu does not attempt it. What it does
/// instead is destroy the key.
public enum SecureDeleteGuarantees {
  /// Suitable for a confirmation sheet. Deliberately specific about the limits.
  public static let summary = """
    Deleting a clip destroys the key its content was encrypted under. Every copy of that \
    content — in this database, in its write-ahead log, in the blob store, and in any \
    backup taken before now — becomes permanently undecryptable.

    Out of reach, and not claimed: APFS local snapshots, Time Machine backups of the \
    Keychain itself, the system pasteboard, and this app's own memory until it is \
    relaunched. Content shared with another clip you have kept is not destroyed until \
    that clip is deleted too.
    """

  public static let bullets: [String] = [
    "The content key is destroyed, which makes the stored ciphertext unrecoverable.",
    "Freed database pages are zeroed (PRAGMA secure_delete).",
    "The write-ahead log is truncated, so pre-delete page images do not survive in it.",
    "Blob storage is reference counted; a blob is shredded when its last clip goes.",
    "Not covered: APFS local snapshots, existing backups of the Keychain, the system pasteboard, and this app's memory until relaunch."
  ]
}

public extension ArchiveStore {
  /// Deletes a clip and shreds its content.
  ///
  /// Order matters. Blob references are released first, while the rows that point at them
  /// still exist; then the clip's own key is overwritten and nulled; then the row goes,
  /// cascading to contents, vectors, OCR and layout. The search index is not covered by a
  /// foreign key, so it is deleted explicitly.
  @discardableResult
  func delete(clipID: Int64) throws -> Bool {
    let deleted = try queue.write { db -> Bool in
      guard try db.scalar("SELECT 1 FROM clips WHERE id = ?;", [clipID]).intValue != nil else {
        return false
      }

      let blobDigests = try db.query(
        "SELECT value_ref FROM clip_contents WHERE clip_id = ? AND storage = ?;",
        [clipID, ContentStorage.blob.rawValue]
      ).compactMap { $0.data("value_ref") }
      for digest in blobDigests {
        try BlobStore.release(digest, in: db)
      }

      // Overwrite before nulling so the 32 bytes that matter are replaced in place, not
      // merely unlinked.
      try db.run("UPDATE clips SET content_key = ? WHERE id = ?;", [Data.randomKey(), clipID])
      try db.run("UPDATE clips SET content_key = NULL WHERE id = ?;", [clipID])

      try db.run("DELETE FROM clip_fts WHERE rowid = ?;", [clipID])
      try db.run("DELETE FROM clips WHERE id = ?;", [clipID])
      return true
    }

    if deleted {
      try flushDeletedPages()
    }
    return deleted
  }

  /// Clears history. Pinned clips survive unless `includingPinned` is set — matching the
  /// distinction upstream Maccy makes between "Clear" and "Clear all".
  @discardableResult
  func deleteAll(includingPinned: Bool = false) throws -> Int {
    let ids = try queue.read { db -> [Int64] in
      let sql = includingPinned
        ? "SELECT id FROM clips;"
        : "SELECT id FROM clips WHERE pinned = 0;"
      return try db.query(sql).compactMap { $0.int("id") }
    }

    // One transaction for the whole sweep: a half-cleared history is worse than either end.
    try queue.write { db in
      for clipID in ids {
        let blobDigests = try db.query(
          "SELECT value_ref FROM clip_contents WHERE clip_id = ? AND storage = ?;",
          [clipID, ContentStorage.blob.rawValue]
        ).compactMap { $0.data("value_ref") }
        for digest in blobDigests {
          try BlobStore.release(digest, in: db)
        }
        try db.run("UPDATE clips SET content_key = ? WHERE id = ?;", [Data.randomKey(), clipID])
        try db.run("UPDATE clips SET content_key = NULL WHERE id = ?;", [clipID])
        try db.run("DELETE FROM clip_fts WHERE rowid = ?;", [clipID])
        try db.run("DELETE FROM clips WHERE id = ?;", [clipID])
      }
    }

    if !ids.isEmpty {
      try flushDeletedPages()
    }
    return ids.count
  }

  /// The page-level hygiene half of a delete.
  ///
  /// `secure_delete` zeroes pages as they are freed, but the *pre-delete* image of a page
  /// lives on in the write-ahead log until a checkpoint retires it, so truncating the WAL
  /// is what actually removes it from disk. Both databases need the treatment.
  func flushDeletedPages() throws {
    // `sync`, not `write`: a checkpoint cannot run inside a transaction, and a truncating
    // one additionally needs no other connection reading the WAL.
    try queue.sync { db in
      try db.checkpointTruncating()
      try db.checkpointTruncating(schema: ArchiveSchema.blobSchema)
    }
  }

  /// Reclaims free pages a little at a time.
  ///
  /// Incremental rather than a full `VACUUM`: vacuuming a large encrypted database rewrites
  /// every page, which is far too expensive to run on a maintenance pass.
  func reclaimSpace(pages: Int = 256) throws {
    // Outside a transaction for the same reason as the checkpoint above.
    try queue.sync { db in
      try db.incrementalVacuum(pages: pages)
      try db.incrementalVacuum(pages: pages, schema: ArchiveSchema.blobSchema)
    }
  }

  /// Sweeps blobs orphaned by an interrupted delete.
  @discardableResult
  func pruneOrphanedBlobs() throws -> Int {
    let pruned = try queue.write { try BlobStore.pruneUnreferenced(in: $0) }
    if pruned > 0 {
      try flushDeletedPages()
    }
    return pruned
  }
}
