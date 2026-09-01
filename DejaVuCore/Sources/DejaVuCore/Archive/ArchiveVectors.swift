import Foundation

/// A clip awaiting embedding, with the text that should be embedded.
public struct PendingEmbedding: Sendable {
  public let clipID: Int64
  public let text: String
  public let isFromOCR: Bool
}

public extension ArchiveStore {
  // MARK: - Vector storage

  func storeVector(_ vector: ClipVector) throws {
    try queue.write { db in
      try db.run(
        """
        INSERT OR REPLACE INTO clip_vectors
          (clip_id, kind, model_version, prefix_version, dims, vec_int8, vec_scale, vec_offset, vec_binary)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """,
        [
          vector.clipID, vector.kind.rawValue, vector.modelVersion, vector.prefixVersion,
          vector.dims, Data(vector.int8.map { UInt8(bitPattern: $0) }),
          Double(vector.scale), Double(vector.offset), vector.binary
        ]
      )
    }
  }

  func vector(for clipID: Int64, kind: VectorKind = .text) throws -> ClipVector? {
    try queue.read { db in
      try db.queryOne("SELECT * FROM clip_vectors WHERE clip_id = ? AND kind = ?;", [clipID, kind.rawValue])
        .flatMap(Self.vector(from:))
    }
  }

  static func vector(from row: SQLiteRow) -> ClipVector? {
    guard let clipID = row.int("clip_id"),
          let kindRaw = row.string("kind"),
          let kind = VectorKind(rawValue: kindRaw),
          let int8Data = row.data("vec_int8"),
          let binary = row.data("vec_binary") else {
      return nil
    }
    return ClipVector(
      clipID: clipID,
      kind: kind,
      modelVersion: row.string("model_version") ?? "",
      prefixVersion: row.string("prefix_version") ?? "",
      dims: Int(row.int("dims") ?? 0),
      int8: int8Data.map { Int8(bitPattern: $0) },
      scale: Float(row.double("vec_scale") ?? 1),
      offset: Float(row.double("vec_offset") ?? 0),
      binary: binary
    )
  }

  /// Every vector of one kind. The graph build reads these in one pass.
  func allVectors(kind: VectorKind = .text) throws -> [ClipVector] {
    try queue.read { db in
      var vectors: [ClipVector] = []
      try db.queryEach("SELECT * FROM clip_vectors WHERE kind = ?;", [kind.rawValue]) { row in
        if let vector = Self.vector(from: row) { vectors.append(vector) }
      }
      return vectors
    }
  }

  /// Just the binary codes, for the coarse search pass — a fraction of the bytes of the
  /// full vectors, which is the entire point of keeping both quantisations.
  func binaryCodes(kind: VectorKind = .text) throws -> [(clipID: Int64, code: Data)] {
    try queue.read { db in
      var codes: [(Int64, Data)] = []
      try db.queryEach("SELECT clip_id, vec_binary FROM clip_vectors WHERE kind = ?;", [kind.rawValue]) { row in
        if let clipID = row.int("clip_id"), let code = row.data("vec_binary") {
          codes.append((clipID, code))
        }
      }
      return codes
    }
  }

  // MARK: - Pipeline queue

  /// Clips still needing an embedding decision, oldest first so a backfill makes visible,
  /// monotonic progress rather than skipping around.
  func pendingEmbeddings(limit: Int = 32) throws -> [PendingEmbedding] {
    try queue.read { db in
      var pending: [PendingEmbedding] = []
      try db.queryEach(
        """
        SELECT c.id AS clip_id, f.body AS body, o.text AS ocr
        FROM clips c
        LEFT JOIN clip_fts f ON f.rowid = c.id
        LEFT JOIN clip_ocr o ON o.clip_id = c.id
        WHERE c.embed_state = ?
        ORDER BY c.id
        LIMIT ?;
        """,
        [EmbedState.pending.rawValue, limit]
      ) { row in
        guard let clipID = row.int("clip_id") else { return }
        let body = row.string("body") ?? ""
        let ocr = row.string("ocr") ?? ""
        // An image's primary representation is its recognised text, which puts screenshots
        // in the same space as text clips — a screenshot of an error next to the error.
        if !body.isEmpty {
          pending.append(PendingEmbedding(clipID: clipID, text: body, isFromOCR: false))
        } else if !ocr.isEmpty {
          pending.append(PendingEmbedding(clipID: clipID, text: ocr, isFromOCR: true))
        } else {
          pending.append(PendingEmbedding(clipID: clipID, text: "", isFromOCR: false))
        }
      }
      return pending
    }
  }

  func pendingEmbeddingCount() throws -> Int {
    Int(try queue.read {
      try $0.scalar("SELECT COUNT(*) FROM clips WHERE embed_state = ?;", [EmbedState.pending.rawValue]).intValue ?? 0
    })
  }

  func setEmbedState(_ state: EmbedState, textClass: TextClass?, simhash: Int64?, clipID: Int64) throws {
    try queue.write { db in
      try db.run(
        "UPDATE clips SET embed_state = ?, text_class = ?, simhash = ? WHERE id = ?;",
        [state.rawValue, textClass?.rawValue, simhash, clipID]
      )
    }
  }

  /// Finds an already-embedded clip whose text is a near-duplicate of `simhash`.
  ///
  /// Uses the banded indexes: any hash within the threshold must agree exactly on at least
  /// one 16-bit band, so this is four indexed probes rather than a scan, and the exact
  /// Hamming distance is then checked on the handful of candidates that come back.
  func nearDuplicate(of simhash: Int64, excluding clipID: Int64) throws -> Int64? {
    try queue.read { db in
      var bandClauses: [String] = []
      var bindings: [SQLiteBindable?] = []
      for band in 0..<4 {
        bandClauses.append("simhash_b\(band) = ?")
        bindings.append((simhash >> Int64(band * 16)) & 65535)
      }
      bindings.append(clipID)
      bindings.append(EmbedState.embedded.rawValue)

      var best: (clipID: Int64, distance: Int)?
      try db.queryEach(
        """
        SELECT id, simhash FROM clips
        WHERE (\(bandClauses.joined(separator: " OR ")))
          AND id != ? AND embed_state = ? AND simhash IS NOT NULL
        LIMIT 64;
        """,
        bindings
      ) { row in
        guard let candidateID = row.int("id"), let candidate = row.int("simhash") else { return }
        let distance = SimHash.distance(simhash, candidate)
        guard distance <= SimHash.nearDuplicateThreshold else { return }
        if best == nil || distance < best!.distance {
          best = (candidateID, distance)
        }
      }
      return best?.clipID
    }
  }

  /// Copies a neighbour's vector onto a near-duplicate clip.
  func copyVector(from sourceID: Int64, to targetID: Int64, kind: VectorKind = .text) throws {
    try queue.write { db in
      try db.run(
        """
        INSERT OR REPLACE INTO clip_vectors
          (clip_id, kind, model_version, prefix_version, dims, vec_int8, vec_scale, vec_offset, vec_binary)
        SELECT ?, kind, model_version, prefix_version, dims, vec_int8, vec_scale, vec_offset, vec_binary
        FROM clip_vectors WHERE clip_id = ? AND kind = ?;
        """,
        [targetID, sourceID, kind.rawValue]
      )
    }
  }

  /// Marks every clip as needing a fresh embedding. Used when the model changes — stale
  /// vectors from a different model must never be compared against new ones.
  @discardableResult
  func invalidateEmbeddings(notMatching modelVersion: String) throws -> Int {
    try queue.write { db in
      try db.run(
        """
        UPDATE clips SET embed_state = ?
        WHERE id IN (SELECT clip_id FROM clip_vectors WHERE kind = ? AND model_version != ?);
        """,
        [EmbedState.pending.rawValue, VectorKind.text.rawValue, modelVersion]
      )
      try db.run("DELETE FROM clip_vectors WHERE kind = ? AND model_version != ?;",
                 [VectorKind.text.rawValue, modelVersion])
      return db.changes
    }
  }
}
