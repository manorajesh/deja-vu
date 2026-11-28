import Foundation

/// Where a clip is in the image-embedding pass. Raw values are persisted; never renumber.
public enum VisualState: Int, Sendable {
  case pending = 0
  case embedded = 1
  case noImage = 2
  case failed = 3
}

public struct VisualBatchResult: Sendable, Equatable {
  public var embedded = 0
  public var noImage = 0
  public var failed = 0
  public var processed: Int { embedded + noImage + failed }

  public init(embedded: Int = 0, noImage: Int = 0, failed: Int = 0) {
    self.embedded = embedded
    self.noImage = noImage
    self.failed = failed
  }
}

public extension ArchiveStore {
  /// Clips that carry an image and have not been through the visual pass yet.
  ///
  /// Text-only clips are settled in bulk first, so the pass never decrypts anything to
  /// discover there was no image in it.
  func pendingVisualClips(limit: Int) throws -> [Int64] {
    let imageTypes = PasteboardType.images.map { "'\($0)'" }.joined(separator: ", ")
    try queue.write { db in
      try db.run(
        """
        UPDATE clips SET visual_state = ?
        WHERE visual_state = ? AND NOT EXISTS (
          SELECT 1 FROM clip_contents cc
          WHERE cc.clip_id = clips.id AND cc.pasteboard_type IN (\(imageTypes))
        );
        """,
        [VisualState.noImage.rawValue, VisualState.pending.rawValue]
      )
    }
    return try queue.read { db in
      try db.query(
        "SELECT id FROM clips WHERE visual_state = ? ORDER BY id DESC LIMIT ?;",
        [VisualState.pending.rawValue, limit]
      ).compactMap { $0.int("id") }
    }
  }

  func pendingVisualCount() throws -> Int {
    Int(try queue.read {
      try $0.scalar("SELECT COUNT(*) FROM clips WHERE visual_state = ?;", [VisualState.pending.rawValue]).intValue ?? 0
    })
  }

  func setVisualState(_ state: VisualState, clipID: Int64) throws {
    try queue.write { try $0.run("UPDATE clips SET visual_state = ? WHERE id = ?;", [state.rawValue, clipID]) }
  }

  /// The clip's best image representation: compressed formats first, because they decode
  /// faster and TIFF is usually the same pixels at many times the size.
  func imageData(of clipID: Int64) throws -> Data? {
    let contents = try contents(of: clipID)
    for type in [PasteboardType.png, PasteboardType.jpeg, PasteboardType.heic, PasteboardType.tiff] {
      if let data = contents.first(where: { $0.pasteboardType == type })?.value { return data }
    }
    return nil
  }

  /// Runs one batch of the visual pass.
  @discardableResult
  func processVisualBatch(embedder: any ImageEmbedder, limit: Int = 8) throws -> VisualBatchResult {
    var result = VisualBatchResult()
    for clipID in try pendingVisualClips(limit: limit) {
      do {
        guard let data = try imageData(of: clipID),
              let vector = try embedder.embed(imageData: data) else {
          try setVisualState(.noImage, clipID: clipID)
          result.noImage += 1
          continue
        }
        let quantized = Quantizer.quantize(vector)
        try storeVector(ClipVector(
          clipID: clipID,
          kind: .visual,
          modelVersion: embedder.modelVersion,
          prefixVersion: "-",
          dims: vector.count,
          int8: quantized.values,
          scale: quantized.scale,
          offset: quantized.offset,
          binary: Quantizer.binarize(vector)
        ))
        try setVisualState(.embedded, clipID: clipID)
        result.embedded += 1
      } catch {
        try? setVisualState(.failed, clipID: clipID)
        result.failed += 1
      }
    }
    return result
  }

  /// The visual counterpart of `invalidateEmbeddings(notMatching:)`.
  @discardableResult
  func invalidateVisualEmbeddings(notMatching modelVersion: String) throws -> Int {
    try queue.write { db in
      try db.run(
        """
        UPDATE clips SET visual_state = ?
        WHERE id IN (SELECT clip_id FROM clip_vectors WHERE kind = ? AND model_version != ?);
        """,
        [VisualState.pending.rawValue, VectorKind.visual.rawValue, modelVersion]
      )
      try db.run("DELETE FROM clip_vectors WHERE kind = ? AND model_version != ?;",
                 [VectorKind.visual.rawValue, modelVersion])
      return db.changes
    }
  }
}
