import Foundation

/// One lexical hit from the archive's full-text index.
public struct SearchHit: Sendable, Equatable {
  public let clipID: Int64
  /// bm25 score. FTS5 returns this negated — more negative is a better match — and it is
  /// kept in that form so ordering is a plain ascending sort.
  public let rank: Double
  public let snippet: String
  public let title: String
  public let timestamp: Date
}

public extension ArchiveStore {
  /// Turns whatever the user typed into a legal FTS5 MATCH expression.
  ///
  /// User input cannot be handed to FTS5 directly: bare `"`, `*`, `(`, `-`, `NEAR` and `OR`
  /// are all operators, so a search for `foo(bar` is a syntax error rather than a search.
  /// Every term is stripped to word characters and quoted, which makes the whole expression
  /// inert; the final term gets a prefix `*` so results narrow as the user keeps typing.
  static func ftsQuery(from raw: String) -> String? {
    let terms = raw
      .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" })
      .map(String.init)
      .filter { !$0.isEmpty }
    guard !terms.isEmpty else { return nil }

    return terms.enumerated()
      .map { index, term in
        let quoted = "\"" + term.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        return index == terms.count - 1 ? quoted + "*" : quoted
      }
      .joined(separator: " ")
  }

  /// Lexical search over plain text and OCR text.
  ///
  /// HTML is deliberately not in the index — markup tokens would swamp real matches — so a
  /// clip that exists only as rich text is findable through its plain-text representation
  /// or not at all.
  func search(_ rawQuery: String, limit: Int = 100) throws -> [SearchHit] {
    guard let match = Self.ftsQuery(from: rawQuery) else { return [] }
    return try queue.read { db in
      var hits: [SearchHit] = []
      try db.queryEach(
        """
        SELECT
          f.clip_id                                        AS clip_id,
          bm25(clip_fts, 1.0, 0.75)                        AS rank,
          snippet(clip_fts, 0, '', '', '…', 12)            AS body_snippet,
          snippet(clip_fts, 1, '', '', '…', 12)            AS ocr_snippet,
          c.title                                          AS title,
          c.last_copied_at                                 AS last_copied_at
        FROM clip_fts f
        JOIN clips c ON c.id = f.clip_id
        WHERE clip_fts MATCH ?
        ORDER BY rank
        LIMIT ?;
        """,
        [match, limit]
      ) { row in
        guard let clipID = row.int("clip_id") else { return }
        let body = row.string("body_snippet") ?? ""
        let ocr = row.string("ocr_snippet") ?? ""
        hits.append(SearchHit(
          clipID: clipID,
          rank: row.double("rank") ?? 0,
          snippet: body.isEmpty ? ocr : body,
          title: row.string("title") ?? "",
          timestamp: row.date("last_copied_at") ?? .distantPast
        ))
      }
      return hits
    }
  }

  /// Search restricted to a date range, so the graph's date slider composes with its search
  /// box rather than resetting it.
  func search(_ rawQuery: String, from: Date, to: Date, limit: Int = 100) throws -> [SearchHit] {
    guard let match = Self.ftsQuery(from: rawQuery) else { return [] }
    return try queue.read { db in
      var hits: [SearchHit] = []
      try db.queryEach(
        """
        SELECT
          f.clip_id                             AS clip_id,
          bm25(clip_fts, 1.0, 0.75)             AS rank,
          snippet(clip_fts, 0, '', '', '…', 12) AS body_snippet,
          snippet(clip_fts, 1, '', '', '…', 12) AS ocr_snippet,
          c.title                               AS title,
          c.last_copied_at                      AS last_copied_at
        FROM clip_fts f
        JOIN clips c ON c.id = f.clip_id
        WHERE clip_fts MATCH ? AND c.last_copied_at BETWEEN ? AND ?
        ORDER BY rank
        LIMIT ?;
        """,
        [match, from, to, limit]
      ) { row in
        guard let clipID = row.int("clip_id") else { return }
        let body = row.string("body_snippet") ?? ""
        let ocr = row.string("ocr_snippet") ?? ""
        hits.append(SearchHit(
          clipID: clipID,
          rank: row.double("rank") ?? 0,
          snippet: body.isEmpty ? ocr : body,
          title: row.string("title") ?? "",
          timestamp: row.date("last_copied_at") ?? .distantPast
        ))
      }
      return hits
    }
  }
}
