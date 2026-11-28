import Foundation

/// The archive's schema, as an append-only list of migrations.
///
/// Never edit a migration that has shipped — add another one. The identifiers are the
/// permanent record of what a given database has had done to it.
public enum ArchiveSchema {
  /// The schema name the blob database is attached under.
  public static let blobSchema = "blobs"

  public static func migrator() -> Migrator {
    var migrator = Migrator()

    migrator.register("001-clips") { db in
      try db.execute("""
        CREATE TABLE clips (
          id                   INTEGER PRIMARY KEY AUTOINCREMENT,
          first_copied_at      REAL    NOT NULL,
          last_copied_at       REAL    NOT NULL,
          copy_count           INTEGER NOT NULL DEFAULT 1,
          source_app_bundle_id TEXT,
          pinned               INTEGER NOT NULL DEFAULT 0,
          -- SHA-256 of the plain text only. Rich types vary between apps for identical
          -- text, so hashing everything would defeat dedupe.
          content_hash         BLOB,
          tier                 INTEGER NOT NULL DEFAULT 0,
          -- Per-clip content key. Destroying this row's key is what makes a delete
          -- irreversible; see SecureDelete. NULL means already shredded.
          content_key          BLOB,
          title                TEXT    NOT NULL DEFAULT '',
          embed_state          INTEGER NOT NULL DEFAULT 0,
          text_class           TEXT,
          simhash              INTEGER,
          image_tier           INTEGER NOT NULL DEFAULT 0,
          tiered_at            REAL
        );
        """)
      // The popup only ever wants "most recent N, hot tier", which this serves directly.
      try db.execute("CREATE INDEX clips_tier_recency ON clips (tier, last_copied_at DESC);")
      try db.execute("CREATE INDEX clips_recency ON clips (last_copied_at DESC);")
      try db.execute("CREATE INDEX clips_content_hash ON clips (content_hash) WHERE content_hash IS NOT NULL;")
      try db.execute("CREATE INDEX clips_pinned ON clips (pinned) WHERE pinned = 1;")
      // Partial index: the embedding pipeline only ever scans for work still outstanding,
      // so the index stays small no matter how large the archive grows.
      try db.execute("CREATE INDEX clips_embed_pending ON clips (id) WHERE embed_state = 0;")
    }

    migrator.register("002-clip-contents") { db in
      try db.execute("""
        CREATE TABLE clip_contents (
          clip_id         INTEGER NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
          pasteboard_type TEXT    NOT NULL,
          -- Either AES-GCM ciphertext (storage = 0) or a blob digest (storage = 1).
          value_ref       BLOB,
          storage         INTEGER NOT NULL DEFAULT 0,
          compression     INTEGER NOT NULL DEFAULT 0,
          byte_count      INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY (clip_id, pasteboard_type)
        );
        """)
      try db.execute("CREATE INDEX clip_contents_clip ON clip_contents (clip_id);")
    }

    migrator.register("003-search") { db in
      // Plain text and OCR text only. HTML is deliberately excluded: markup tokens
      // (div, span, style, hex colours) pollute the index and swamp real matches.
      try db.execute("""
        CREATE VIRTUAL TABLE clip_fts USING fts5(
          body,
          ocr,
          clip_id UNINDEXED,
          tokenize = 'unicode61 remove_diacritics 2'
        );
        """)
      try db.execute("""
        CREATE TABLE clip_ocr (
          clip_id    INTEGER PRIMARY KEY REFERENCES clips(id) ON DELETE CASCADE,
          text       TEXT    NOT NULL,
          char_count INTEGER NOT NULL
        );
        """)
    }

    migrator.register("004-vectors") { db in
      try db.execute("""
        CREATE TABLE clip_vectors (
          clip_id        INTEGER NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
          kind           TEXT    NOT NULL,
          model_version  TEXT    NOT NULL,
          prefix_version TEXT    NOT NULL,
          dims           INTEGER NOT NULL,
          vec_int8       BLOB    NOT NULL,
          vec_scale      REAL    NOT NULL,
          vec_offset     REAL    NOT NULL,
          vec_binary     BLOB    NOT NULL,
          PRIMARY KEY (clip_id, kind)
        );
        """)
      try db.execute("CREATE INDEX clip_vectors_kind ON clip_vectors (kind);")
    }

    migrator.register("005-layout") { db in
      try db.execute("""
        CREATE TABLE clip_layout (
          clip_id        INTEGER PRIMARY KEY REFERENCES clips(id) ON DELETE CASCADE,
          x              REAL    NOT NULL,
          y              REAL    NOT NULL,
          layout_version INTEGER NOT NULL DEFAULT 0
        );
        """)
    }

    migrator.register("006-blobs") { db in
      // Lives in the attached database, so pruning blobs neither locks nor bloats the
      // database the popup and graph read from.
      try db.execute("""
        CREATE TABLE \(ArchiveSchema.blobSchema).blob_store (
          digest      BLOB    PRIMARY KEY,
          -- Per-blob key, separate from any clip's. The same screenshot copied five times
          -- is one blob shared by five clips, so it cannot be sealed under one clip's key.
          content_key BLOB,
          bytes       BLOB    NOT NULL,
          byte_count  INTEGER NOT NULL,
          compression INTEGER NOT NULL DEFAULT 0,
          refcount    INTEGER NOT NULL DEFAULT 0,
          created_at  REAL    NOT NULL
        );
        """)
      try db.execute("""
        CREATE INDEX \(ArchiveSchema.blobSchema).blob_store_unreferenced
          ON blob_store (refcount) WHERE refcount <= 0;
        """)
    }

    migrator.register("007-projection-view") { db in
      // A view rather than a materialised table: the graph's read is a three-way join on
      // indexed integer primary keys, which SQLite serves in milliseconds even at 100k
      // rows, and a view cannot drift out of sync with its sources the way a duplicated
      // table can. Materialise it later only if profiling actually demands it.
      try db.execute("""
        CREATE VIEW clip_projection AS
        SELECT
          c.id                   AS clip_id,
          c.last_copied_at       AS timestamp,
          c.source_app_bundle_id AS source_app_bundle_id,
          c.content_hash         AS content_hash,
          c.title                AS title,
          l.x                    AS x,
          l.y                    AS y,
          l.layout_version       AS layout_version,
          EXISTS (
            SELECT 1 FROM clip_contents cc
            WHERE cc.clip_id = c.id
              AND cc.pasteboard_type IN ('public.png', 'public.tiff', 'public.jpeg', 'public.heic')
          )                      AS has_image
        FROM clips c
        LEFT JOIN clip_layout l ON l.clip_id = c.id;
        """)
    }

    migrator.register("008-simhash-bands") { db in
      // Near-duplicate lookup by brute force is O(n) per clip, which is O(n^2) over a
      // backfill and hopeless at archive scale. Banding fixes that: split the 64-bit
      // SimHash into four 16-bit bands, and by the pigeonhole principle any two hashes
      // within 3 bits of each other must agree exactly on at least one band. So a candidate
      // lookup becomes four indexed equality probes instead of a full scan.
      //
      // Generated columns rather than maintained ones: they cannot drift from `simhash`.
      // The `& 65535` matters — `simhash` is signed, so the shift is arithmetic.
      for band in 0..<4 {
        try db.execute("""
          ALTER TABLE clips ADD COLUMN simhash_b\(band) INTEGER
            GENERATED ALWAYS AS ((simhash >> \(band * 16)) & 65535) VIRTUAL;
          """)
        try db.execute("""
          CREATE INDEX clips_simhash_b\(band) ON clips (simhash_b\(band))
            WHERE simhash IS NOT NULL;
          """)
      }
    }

    migrator.register("009-visual-state") { db in
      // Image vectors are a second, independent pass: a screenshot gets its text vector
      // from OCR and its visual vector from its pixels, and neither should wait on the
      // other. 0 = pending, 1 = embedded, 2 = no image, 3 = failed.
      try db.execute("ALTER TABLE clips ADD COLUMN visual_state INTEGER NOT NULL DEFAULT 0;")
      try db.execute("CREATE INDEX clips_visual_pending ON clips (id) WHERE visual_state = 0;")
    }

    return migrator
  }
}
