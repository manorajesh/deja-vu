import Foundation

/// What normalising one clip achieved, so a maintenance run can be reported honestly.
public struct NormalizationResult: Sendable, Equatable {
  public var clipsDemoted: Int = 0
  public var representationsDropped: Int = 0
  public var bytesReclaimed: Int64 = 0

  public init(clipsDemoted: Int = 0, representationsDropped: Int = 0, bytesReclaimed: Int64 = 0) {
    self.clipsDemoted = clipsDemoted
    self.representationsDropped = representationsDropped
    self.bytesReclaimed = bytesReclaimed
  }
}

public extension ArchiveStore {
  /// Moves everything past the hot window into the archive, normalising on the way.
  ///
  /// This is the *only* place normalisation happens. The capture path stays exactly as
  /// upstream wrote it: whatever was on the pasteboard is what gets written, because
  /// deciding what to throw away is not something to do while the user is waiting.
  ///
  /// Pinned clips never leave the hot tier — they are pinned precisely so they stay to hand.
  @discardableResult
  func demoteToArchive(keepingHot hotWindow: Int) throws -> NormalizationResult {
    let candidates = try queue.read { db in
      try db.query(
        """
        SELECT id FROM clips
        WHERE tier = ? AND pinned = 0
        ORDER BY last_copied_at DESC
        LIMIT -1 OFFSET ?;
        """,
        [ClipTier.hot.rawValue, hotWindow]
      ).compactMap { $0.int("id") }
    }
    guard !candidates.isEmpty else { return NormalizationResult() }

    var result = NormalizationResult()
    // Chunked rather than one giant transaction: a demotion pass over an imported history
    // can touch tens of thousands of clips, and holding a write lock for all of them would
    // stall capture.
    for chunk in candidates.chunked(into: 256) {
      try queue.write { db in
        for clipID in chunk {
          let dropped = try normalizeRepresentations(clipID: clipID, in: db)
          result.representationsDropped += dropped.count
          result.bytesReclaimed += dropped.bytes
          try db.run("UPDATE clips SET tier = ? WHERE id = ?;", [ClipTier.archived.rawValue, clipID])
          result.clipsDemoted += 1
        }
      }
    }
    return result
  }

  /// Drops representations that carry no information the clip does not already have.
  ///
  /// The big one is TIFF alongside PNG: the same pixels, at roughly fifty times the size.
  /// A TIFF can be regenerated from the PNG on demand if something ever asks to paste one,
  /// so keeping both is pure waste.
  @discardableResult
  internal func normalizeRepresentations(
    clipID: Int64,
    in db: SQLiteConnection
  ) throws -> (count: Int, bytes: Int64) {
    let rows = try db.query(
      "SELECT pasteboard_type, storage, value_ref, byte_count FROM clip_contents WHERE clip_id = ?;",
      [clipID]
    )
    let types = Set(rows.compactMap { $0.string("pasteboard_type") })
    guard types.contains(PasteboardType.png), types.contains(PasteboardType.tiff) else {
      return (0, 0)
    }

    guard let tiff = rows.first(where: { $0.string("pasteboard_type") == PasteboardType.tiff }) else {
      return (0, 0)
    }
    let bytes = tiff.int("byte_count") ?? 0
    if ContentStorage(rawValue: Int(tiff.int("storage") ?? 0)) == .blob, let digest = tiff.data("value_ref") {
      try BlobStore.release(digest, in: db)
    }
    try db.run(
      "DELETE FROM clip_contents WHERE clip_id = ? AND pasteboard_type = ?;",
      [clipID, PasteboardType.tiff]
    )
    return (1, bytes)
  }

  /// How many clips are eligible for demotion right now, for a maintenance preview.
  func demotionCandidateCount(keepingHot hotWindow: Int) throws -> Int {
    Int(try queue.read { db in
      try db.scalar(
        "SELECT MAX(COUNT(*) - ?, 0) FROM clips WHERE tier = ? AND pinned = 0;",
        [hotWindow, ClipTier.hot.rawValue]
      ).intValue ?? 0
    })
  }
}

extension Array {
  /// Splits work into transaction-sized batches.
  func chunked(into size: Int) -> [[Element]] {
    guard size > 0 else { return [self] }
    return stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
  }
}
