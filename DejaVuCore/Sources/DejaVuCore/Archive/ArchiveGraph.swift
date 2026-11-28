import Foundation

public extension ArchiveStore {
  // MARK: - Layout persistence

  func layout() throws -> [Int64: LayoutPoint] {
    try queue.read { db in
      var points: [Int64: LayoutPoint] = [:]
      try db.queryEach("SELECT clip_id, x, y FROM clip_layout;") { row in
        guard let clipID = row.int("clip_id"), let x = row.double("x"), let y = row.double("y") else { return }
        points[clipID] = LayoutPoint(x: x, y: y)
      }
      return points
    }
  }

  func saveLayout(_ points: [Int64: LayoutPoint], version: Int) throws {
    // Chunked so a relayout of a large archive does not hold one enormous write lock.
    for chunk in Array(points).chunked(into: 512) {
      try queue.write { db in
        for (clipID, point) in chunk {
          try db.run(
            """
            INSERT INTO clip_layout (clip_id, x, y, layout_version) VALUES (?, ?, ?, ?)
            ON CONFLICT(clip_id) DO UPDATE SET x = excluded.x, y = excluded.y, layout_version = excluded.layout_version;
            """,
            [clipID, point.x, point.y, version]
          )
        }
      }
    }
  }

  func setLayoutPoint(_ point: LayoutPoint, clipID: Int64, version: Int) throws {
    try queue.write { db in
      try db.run(
        """
        INSERT INTO clip_layout (clip_id, x, y, layout_version) VALUES (?, ?, ?, ?)
        ON CONFLICT(clip_id) DO UPDATE SET x = excluded.x, y = excluded.y, layout_version = excluded.layout_version;
        """,
        [clipID, point.x, point.y, version]
      )
    }
  }

  func currentLayoutVersion() throws -> Int {
    Int(try queue.read {
      try $0.scalar("SELECT COALESCE(MAX(layout_version), 0) FROM clip_layout;").intValue ?? 0
    })
  }

  // MARK: - Projection

  /// What the graph view draws: position, time, provenance, title — and no content.
  ///
  /// Reads the `clip_projection` view, which never touches `clip_contents`, so panning
  /// around the map never decrypts a payload. Content is fetched only when a node is
  /// actually selected.
  func projections(from: Date? = nil, to: Date? = nil, limit: Int = 20_000) throws -> [ClipProjection] {
    try queue.read { db in
      var projections: [ClipProjection] = []
      var conditions = ["x IS NOT NULL"]
      var bindings: [SQLiteBindable?] = []
      if let from {
        conditions.append("timestamp >= ?")
        bindings.append(from)
      }
      if let to {
        conditions.append("timestamp <= ?")
        bindings.append(to)
      }
      bindings.append(limit)

      try db.queryEach(
        """
        SELECT clip_id, timestamp, source_app_bundle_id, title, x, y, has_image
        FROM clip_projection
        WHERE \(conditions.joined(separator: " AND "))
        ORDER BY timestamp DESC
        LIMIT ?;
        """,
        bindings
      ) { row in
        guard let clipID = row.int("clip_id"),
              let timestamp = row.date("timestamp"),
              let x = row.double("x"), let y = row.double("y") else { return }
        projections.append(ClipProjection(
          clipID: clipID,
          timestamp: timestamp,
          sourceAppBundleID: row.string("source_app_bundle_id"),
          x: x,
          y: y,
          title: row.string("title") ?? "",
          hasImage: row.bool("has_image") ?? false
        ))
      }
      return projections
    }
  }

  /// The full span of the archive, for the date slider's extents.
  func dateRange() throws -> ClosedRange<Date>? {
    try queue.read { db in
      guard let row = try db.queryOne("SELECT MIN(last_copied_at) AS lo, MAX(last_copied_at) AS hi FROM clips;"),
            let low = row.date("lo"), let high = row.date("hi"), low <= high else {
        return nil
      }
      return low...high
    }
  }

  /// Clips ordered by time, for building temporal-session edges.
  func timeline(limit: Int = 50_000) throws -> [(clipID: Int64, timestamp: Date, app: String?)] {
    try queue.read { db in
      var rows: [(Int64, Date, String?)] = []
      try db.queryEach(
        "SELECT id, last_copied_at, source_app_bundle_id FROM clips ORDER BY last_copied_at ASC LIMIT ?;",
        [limit]
      ) { row in
        guard let clipID = row.int("id"), let timestamp = row.date("last_copied_at") else { return }
        rows.append((clipID, timestamp, row.string("source_app_bundle_id")))
      }
      return rows
    }
  }
}

public extension ArchiveStore {
  /// Every clip that has a vector of any kind.
  func vectoredClipIDs() throws -> Set<Int64> {
    try queue.read { db in
      Set(try db.query("SELECT DISTINCT clip_id FROM clip_vectors;").compactMap { $0.int("clip_id") })
    }
  }

  /// Clips that are settled — embedded, skipped or failed — but not on the map yet.
  ///
  /// Pending clips are left out: they will have a vector shortly, and placing them by time
  /// first would only move them twice.
  func unplacedClipIDs(limit: Int) throws -> [Int64] {
    try queue.read { db in
      try db.query(
        """
        SELECT c.id AS id FROM clips c
        LEFT JOIN clip_layout l ON l.clip_id = c.id
        WHERE l.clip_id IS NULL AND c.embed_state != ? AND c.visual_state != ?
        ORDER BY c.last_copied_at DESC
        LIMIT ?;
        """,
        [EmbedState.pending.rawValue, VisualState.pending.rawValue, limit]
      ).compactMap { $0.int("id") }
    }
  }

  /// Forgets every position, so the next relayout anneals from scratch.
  ///
  /// Only for a change of embedding model: positions learned in one vector space are a
  /// misleading starting point in another, and refining them would preserve structure that
  /// no longer exists.
  func resetLayout() throws {
    try queue.write { try $0.run("DELETE FROM clip_layout;") }
  }
}
