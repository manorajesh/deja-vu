import Foundation

public enum ArchiveError: Error, CustomStringConvertible {
  /// An archive exists on disk but its key could not be found.
  case keyMissingForExistingArchive(String)

  public var description: String {
    switch self {
    case .keyMissingForExistingArchive(let path):
      return """
        An encrypted archive already exists at \(path), but its key is not in the Keychain, \
        so it cannot be opened. This happens if the Keychain was reset, or if the app was \
        rebuilt with a different signing identity. The archive's contents are not \
        recoverable without that key. Move the file aside to start a new archive.
        """
    }
  }
}

/// A clip on its way into the archive.
public struct NewClip: Sendable {
  public var contents: [ClipContent]
  public var sourceAppBundleID: String?
  public var title: String
  public var firstCopiedAt: Date
  public var lastCopiedAt: Date
  public var pinned: Bool
  public var tier: ClipTier
  /// Recognised text for an image clip. Kept forever, independently of the image tier:
  /// pixels degrade, text does not.
  public var ocrText: String?

  public init(
    contents: [ClipContent],
    sourceAppBundleID: String? = nil,
    title: String = "",
    firstCopiedAt: Date = Date(),
    lastCopiedAt: Date = Date(),
    pinned: Bool = false,
    tier: ClipTier = .hot,
    ocrText: String? = nil
  ) {
    self.contents = contents
    self.sourceAppBundleID = sourceAppBundleID
    self.title = title
    self.firstCopiedAt = firstCopiedAt
    self.lastCopiedAt = lastCopiedAt
    self.pinned = pinned
    self.tier = tier
    self.ocrText = ocrText
  }

  /// The plain-text representation, which is what gets hashed for dedupe and indexed for
  /// search. Rich types vary between applications for identical text, so they are not part
  /// of either.
  public var plainText: String? {
    guard let data = contents.first(where: { $0.pasteboardType == PasteboardType.string })?.value else {
      return nil
    }
    return String(data: data, encoding: .utf8)
  }
}

/// The archive: everything ever copied, encrypted at rest, queried lazily.
public final class ArchiveStore: @unchecked Sendable {
  /// Payloads at or above this go to the blob store; smaller ones stay inline in the row.
  /// Sized so that ordinary text and markup stay in the main database — where a single
  /// query can fetch a whole clip — while images, which dominate on size and are usually
  /// shared, do not bloat it.
  public static let blobThreshold = 64 * 1024

  public let queue: DatabaseQueue
  public let directory: URL
  private let keyStore: ArchiveKeyStore

  static let mainKeyName = "archive-main"
  static let blobKeyName = "archive-blobs"

  public var databaseURL: URL { directory.appendingPathComponent("Archive.sqlite") }
  public var blobDatabaseURL: URL { directory.appendingPathComponent("Blobs.sqlite") }

  /// Opens (creating if needed) the archive in `directory`, taking its keys from `keyStore`.
  public init(directory: URL, keyStore: ArchiveKeyStore) throws {
    self.directory = directory
    self.keyStore = keyStore
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let (mainKey, mainKeyIsNew) = try keyStore.loadOrCreateKey(named: Self.mainKeyName)
    let (blobKey, _) = try keyStore.loadOrCreateKey(named: Self.blobKeyName)

    // Computed locally: `queue` is not initialised yet, so the computed properties that
    // derive these paths are not available to `self` here.
    let mainPath = directory.appendingPathComponent("Archive.sqlite").path
    let blobPath = directory.appendingPathComponent("Blobs.sqlite").path

    // A freshly minted key alongside a database that already exists means the real key was
    // not found — a keychain reset, a re-signed binary, a different user. Opening would
    // fail with a confusing "file is not a database"; worse, anything that treated that as
    // "start fresh" would strand the archive behind a key nobody has. Say so instead.
    if mainKeyIsNew, FileManager.default.fileExists(atPath: mainPath),
       (try? FileManager.default.attributesOfItem(atPath: mainPath)[.size] as? Int).flatMap({ $0 }) ?? 0 > 0 {
      throw ArchiveError.keyMissingForExistingArchive(mainPath)
    }

    let connection = try SQLiteConnection(path: mainPath, key: mainKey)
    try connection.configureForArchive()
    try connection.attach(path: blobPath, as: ArchiveSchema.blobSchema, key: blobKey)
    // The attached database needs the same hygiene; pragmas are per-schema.
    try connection.execute("PRAGMA \(quoteIdentifier(ArchiveSchema.blobSchema)).auto_vacuum = INCREMENTAL;")
    try connection.execute("PRAGMA \(quoteIdentifier(ArchiveSchema.blobSchema)).secure_delete = ON;")
    try connection.execute("PRAGMA \(quoteIdentifier(ArchiveSchema.blobSchema)).journal_mode = WAL;")

    queue = DatabaseQueue(connection: connection)
    try ArchiveSchema.migrator().migrate(queue)
  }

  // MARK: - Writing

  /// Inserts a clip and everything hanging off it, in one transaction.
  @discardableResult
  public func insert(_ clip: NewClip) throws -> Int64 {
    try queue.write { db in
      let plainText = clip.plainText
      let contentHash = plainText.map { ContentCipher.digest(Data($0.utf8)) }
      let contentKey = Data.randomKey()

      try db.run(
        """
        INSERT INTO clips (
          first_copied_at, last_copied_at, copy_count, source_app_bundle_id,
          pinned, content_hash, tier, content_key, title, embed_state
        ) VALUES (?, ?, 1, ?, ?, ?, ?, ?, ?, ?);
        """,
        [
          clip.firstCopiedAt, clip.lastCopiedAt, clip.sourceAppBundleID,
          clip.pinned, contentHash, clip.tier.rawValue, contentKey, clip.title,
          EmbedState.pending.rawValue
        ]
      )
      let clipID = db.lastInsertRowID

      for content in clip.contents {
        try writeContent(content, clipID: clipID, contentKey: contentKey, in: db)
      }

      if let ocrText = clip.ocrText, !ocrText.isEmpty {
        try db.run(
          "INSERT INTO clip_ocr (clip_id, text, char_count) VALUES (?, ?, ?);",
          [clipID, ocrText, ocrText.count]
        )
      }

      try indexForSearch(clipID: clipID, body: plainText, ocr: clip.ocrText, in: db)
      return clipID
    }
  }

  internal func writeContent(
    _ content: ClipContent,
    clipID: Int64,
    contentKey: Data,
    in db: SQLiteConnection
  ) throws {
    if content.value.count >= Self.blobThreshold {
      let digest = try BlobStore.retain(content.value, in: db)
      try db.run(
        """
        INSERT OR REPLACE INTO clip_contents (clip_id, pasteboard_type, value_ref, storage, compression, byte_count)
        VALUES (?, ?, ?, ?, ?, ?);
        """,
        [clipID, content.pasteboardType, digest, ContentStorage.blob.rawValue,
         CompressionAlgorithm.none.rawValue, content.value.count]
      )
    } else {
      let (payload, algorithm) = Compressor.compress(content.value)
      let sealed = try ContentCipher.seal(payload, with: contentKey)
      try db.run(
        """
        INSERT OR REPLACE INTO clip_contents (clip_id, pasteboard_type, value_ref, storage, compression, byte_count)
        VALUES (?, ?, ?, ?, ?, ?);
        """,
        [clipID, content.pasteboardType, sealed, ContentStorage.inline.rawValue,
         algorithm.rawValue, content.value.count]
      )
    }
  }

  private func indexForSearch(clipID: Int64, body: String?, ocr: String?, in db: SQLiteConnection) throws {
    guard (body?.isEmpty == false) || (ocr?.isEmpty == false) else { return }
    // rowid = clip_id so that deleting a clip's index entry is a primary-key hit rather
    // than a scan of the whole index.
    try db.run(
      "INSERT INTO clip_fts (rowid, body, ocr, clip_id) VALUES (?, ?, ?, ?);",
      [clipID, body ?? "", ocr ?? "", clipID]
    )
  }

  /// Records another copy of an existing clip: bumps the count and the recency, without
  /// rewriting any content.
  public func recordRepeatCopy(clipID: Int64, at date: Date = Date()) throws {
    try queue.write { db in
      try db.run(
        "UPDATE clips SET copy_count = copy_count + 1, last_copied_at = ? WHERE id = ?;",
        [date, clipID]
      )
    }
  }

  /// Brings an existing clip back to the hot tier as a fresh copy, keeping its identity.
  ///
  /// Re-copying something is the strongest signal there is that it matters, and deleting
  /// the old row to insert a new one would throw away exactly what makes the archive worth
  /// having: its embedding, its place on the map, its first-copied date. So the row stays,
  /// and only what the new copy actually changes is written. When `contents` is given the
  /// representations are replaced (the plain text is identical by construction, so the
  /// embedding stays valid); when nil the stored ones are kept.
  @discardableResult
  public func recopy(
    clipID: Int64,
    at date: Date,
    sourceAppBundleID: String?,
    title: String?,
    contents: [ClipContent]? = nil
  ) throws -> ClipRecord? {
    try queue.write { db in
      guard let key = try db.scalar("SELECT content_key FROM clips WHERE id = ?;", [clipID]).dataValue else {
        return nil
      }
      try db.run(
        """
        UPDATE clips SET
          copy_count = copy_count + 1,
          last_copied_at = ?,
          tier = ?,
          source_app_bundle_id = COALESCE(?, source_app_bundle_id),
          title = CASE WHEN ? IS NULL OR ? = '' THEN title ELSE ? END
        WHERE id = ?;
        """,
        [date, ClipTier.hot.rawValue, sourceAppBundleID, title, title, title, clipID]
      )
      if let contents, !contents.isEmpty {
        let blobDigests = try db.query(
          "SELECT value_ref FROM clip_contents WHERE clip_id = ? AND storage = ?;",
          [clipID, ContentStorage.blob.rawValue]
        ).compactMap { $0.data("value_ref") }
        try db.run("DELETE FROM clip_contents WHERE clip_id = ?;", [clipID])
        // Retain the new references before releasing the old ones, so a blob shared by
        // both is never momentarily unreferenced and shredded.
        for content in contents {
          try writeContent(content, clipID: clipID, contentKey: key, in: db)
        }
        for digest in blobDigests {
          try BlobStore.release(digest, in: db)
        }
        // New representations may include an image the old copy lacked.
        try db.run(
          "UPDATE clips SET image_tier = 0, tiered_at = NULL, visual_state = 0 WHERE id = ?;",
          [clipID]
        )
      }
      return try db.queryOne("SELECT * FROM clips WHERE id = ?;", [clipID]).map(ClipRecord.init(row:))
    }
  }

  public func setPinned(_ pinned: Bool, clipID: Int64) throws {
    try queue.write { try $0.run("UPDATE clips SET pinned = ? WHERE id = ?;", [pinned, clipID]) }
  }

  public func setTitle(_ title: String, clipID: Int64) throws {
    try queue.write { try $0.run("UPDATE clips SET title = ? WHERE id = ?;", [title, clipID]) }
  }

  /// Stores recognised text, folds it into the search index, and re-queues the clip for
  /// embedding.
  ///
  /// The re-queue matters: an image clip is written before Vision finishes, so at insert
  /// time it has no text at all and the pipeline would classify it as empty and skip it
  /// permanently. Recognised text is an image's primary representation for the map, so its
  /// arrival has to reopen that decision.
  public func setOCRText(_ text: String, clipID: Int64) throws {
    try queue.write { db in
      try db.run(
        "INSERT OR REPLACE INTO clip_ocr (clip_id, text, char_count) VALUES (?, ?, ?);",
        [clipID, text, text.count]
      )
      try db.run(
        "UPDATE clips SET embed_state = ? WHERE id = ? AND embed_state != ?;",
        [EmbedState.pending.rawValue, clipID, EmbedState.embedded.rawValue]
      )
      let body = try db.scalar("SELECT body FROM clip_fts WHERE rowid = ?;", [clipID]).stringValue
      try db.run("DELETE FROM clip_fts WHERE rowid = ?;", [clipID])
      try db.run(
        "INSERT INTO clip_fts (rowid, body, ocr, clip_id) VALUES (?, ?, ?, ?);",
        [clipID, body ?? "", text, clipID]
      )
    }
  }

  // MARK: - Reading

  public func clip(id: Int64) throws -> ClipRecord? {
    try queue.read { db in
      try db.queryOne("SELECT * FROM clips WHERE id = ?;", [id]).map(ClipRecord.init(row:))
    }
  }

  /// The popup's read: most recent first, hot tier only, capped.
  public func recentClips(limit: Int, tier: ClipTier? = .hot) throws -> [ClipRecord] {
    try queue.read { db in
      if let tier {
        return try db
          .query("SELECT * FROM clips WHERE tier = ? ORDER BY last_copied_at DESC LIMIT ?;", [tier.rawValue, limit])
          .map(ClipRecord.init(row:))
      }
      return try db
        .query("SELECT * FROM clips ORDER BY last_copied_at DESC LIMIT ?;", [limit])
        .map(ClipRecord.init(row:))
    }
  }

  public func pinnedClips() throws -> [ClipRecord] {
    try queue.read { db in
      try db.query("SELECT * FROM clips WHERE pinned = 1 ORDER BY last_copied_at DESC;").map(ClipRecord.init(row:))
    }
  }

  /// Finds an existing clip with identical plain text.
  public func clip(matchingContentHash hash: Data) throws -> ClipRecord? {
    try queue.read { db in
      try db
        .queryOne("SELECT * FROM clips WHERE content_hash = ? ORDER BY last_copied_at DESC LIMIT 1;", [hash])
        .map(ClipRecord.init(row:))
    }
  }

  public func contents(of clipID: Int64) throws -> [ClipContent] {
    try queue.read { db in
      guard let contentKey = try db.scalar("SELECT content_key FROM clips WHERE id = ?;", [clipID]).dataValue else {
        throw ContentCipherError.keyDestroyed
      }
      var results: [ClipContent] = []
      try db.queryEach(
        "SELECT pasteboard_type, value_ref, storage, compression FROM clip_contents WHERE clip_id = ?;",
        [clipID]
      ) { row in
        guard let type = row.string("pasteboard_type"), let ref = row.data("value_ref") else { return }
        let storage = ContentStorage(rawValue: Int(row.int("storage") ?? 0)) ?? .inline
        switch storage {
        case .blob:
          if let bytes = try BlobStore.load(ref, in: db) {
            results.append(ClipContent(pasteboardType: type, value: bytes))
          }
        case .inline:
          let algorithm = CompressionAlgorithm(rawValue: Int(row.int("compression") ?? 0)) ?? .none
          let plain = try Compressor.decompress(ContentCipher.open(ref, with: contentKey), algorithm: algorithm)
          results.append(ClipContent(pasteboardType: type, value: plain))
        }
      }
      return results
    }
  }

  public func content(of clipID: Int64, type: String) throws -> Data? {
    try contents(of: clipID).first { $0.pasteboardType == type }?.value
  }

  public func ocrText(of clipID: Int64) throws -> String? {
    try queue.read { try $0.scalar("SELECT text FROM clip_ocr WHERE clip_id = ?;", [clipID]).stringValue }
  }

  /// The pasteboard types a clip has, without decrypting anything.
  public func contentTypes(of clipID: Int64) throws -> [String] {
    try queue.read { db in
      try db
        .query("SELECT pasteboard_type FROM clip_contents WHERE clip_id = ?;", [clipID])
        .compactMap { $0.string("pasteboard_type") }
    }
  }

  // MARK: - Counts

  public func clipCount(tier: ClipTier? = nil) throws -> Int {
    try queue.read { db in
      if let tier {
        return Int(try db.scalar("SELECT COUNT(*) FROM clips WHERE tier = ?;", [tier.rawValue]).intValue ?? 0)
      }
      return Int(try db.scalar("SELECT COUNT(*) FROM clips;").intValue ?? 0)
    }
  }

  /// On-disk size of every file the archive owns, including the write-ahead logs.
  public var onDiskByteCount: Int64 {
    let names = ["Archive.sqlite", "Archive.sqlite-wal", "Archive.sqlite-shm",
                 "Blobs.sqlite", "Blobs.sqlite-wal", "Blobs.sqlite-shm"]
    return names.reduce(into: Int64(0)) { total, name in
      let path = directory.appendingPathComponent(name).path
      let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? Int64
      total += size ?? 0
    }
  }
}
