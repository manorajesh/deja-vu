import Foundation

/// What to include in an export.
public struct ExportScope: Sendable {
  public var dateRange: ClosedRange<Date>?
  public var tier: ClipTier?
  public var includeImages: Bool
  public var includeVectors: Bool

  public static let everything = ExportScope(dateRange: nil, tier: nil, includeImages: true, includeVectors: false)

  public init(dateRange: ClosedRange<Date>? = nil, tier: ClipTier? = nil, includeImages: Bool = true, includeVectors: Bool = false) {
    self.dateRange = dateRange
    self.tier = tier
    self.includeImages = includeImages
    self.includeVectors = includeVectors
  }
}

public struct ExportManifest: Codable, Sendable, Equatable {
  public var schemaVersion: Int
  public var generatedAt: String
  public var application: String
  public var clipCount: Int
  public var blobCount: Int
  public var vectorCount: Int
  public var modelVersion: String?
  public var prefixVersion: String?
  public var earliestClip: String?
  public var latestClip: String?
  public var includesImages: Bool
  public var includesVectors: Bool
  /// Spelled out in the file itself, so a bundle found later on a disk is self-describing.
  public var warning: String
}

public struct ExportResult: Sendable, Equatable {
  public var clipsWritten: Int = 0
  public var blobsWritten: Int = 0
  public var vectorsWritten: Int = 0
  public var bytesWritten: Int64 = 0
  public var directory: URL?
}

/// Plaintext export.
///
/// **This is the highest-risk surface in the application.** The bundle is the plaintext of
/// everything the user has ever copied, written to a location they choose, which may well be
/// inside a folder that syncs to someone else's servers. Encryption, per-clip keys and
/// crypto-shredding all stop at the moment this runs. Hence: an explicit confirmation
/// describing what the bundle contains, a check for known sync folders, and the warning
/// written into the manifest so the bundle explains itself if it turns up later.
public enum Exporter {
  public static let schemaVersion = 1

  public static let iso8601: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(identifier: "UTC")
    return formatter
  }()

  /// A directory bundle rather than one file: `clips.jsonl` stays greppable and diffable,
  /// and blobs stay as blobs instead of tripling in size as base64 inside a single document.
  public static func export(
    from store: ArchiveStore,
    to parentDirectory: URL,
    scope: ExportScope = .everything,
    now: Date = Date(),
    shouldContinue: () -> Bool = { true },
    onProgress: ((Int, Int) -> Void)? = nil
  ) throws -> ExportResult {
    let manager = FileManager.default
    let stamp = DateFormatter()
    stamp.dateFormat = "yyyy-MM-dd-HHmmss"
    stamp.timeZone = TimeZone(identifier: "UTC")
    let directory = parentDirectory.appendingPathComponent("deja-vu-export-\(stamp.string(from: now))")
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    let blobsDirectory = directory.appendingPathComponent("blobs")
    try manager.createDirectory(at: blobsDirectory, withIntermediateDirectories: true)

    let clipsURL = directory.appendingPathComponent("clips.jsonl")
    manager.createFile(atPath: clipsURL.path, contents: nil)
    let handle = try FileHandle(forWritingTo: clipsURL)
    defer { try? handle.close() }

    var result = ExportResult()
    result.directory = directory
    var writtenBlobs = Set<String>()
    var modelVersion: String?
    var prefixVersion: String?
    var earliest: Date?
    var latest: Date?

    let ids = try clipIDs(in: store, scope: scope)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]

    for (index, clipID) in ids.enumerated() {
      guard shouldContinue() else { break }
      guard let record = try store.clip(id: clipID) else { continue }

      var contents: [ExportedContent] = []
      // A clip whose key was destroyed cannot be read; skip it rather than aborting the
      // whole export.
      let decrypted = (try? store.contents(of: clipID)) ?? []
      for content in decrypted {
        if !scope.includeImages, PasteboardType.images.contains(content.pasteboardType) { continue }

        if PasteboardType.images.contains(content.pasteboardType) || content.value.count > 64 * 1024 {
          let digest = ContentCipher.digest(content.value).map { String(format: "%02x", $0) }.joined()
          if !writtenBlobs.contains(digest) {
            let blobURL = blobsDirectory.appendingPathComponent(digest + extensionFor(content.pasteboardType))
            try content.value.write(to: blobURL)
            writtenBlobs.insert(digest)
            result.blobsWritten += 1
            result.bytesWritten += Int64(content.value.count)
          }
          contents.append(ExportedContent(
            type: content.pasteboardType,
            encoding: "blob",
            text: nil,
            base64: nil,
            blob: digest + extensionFor(content.pasteboardType),
            byteCount: content.value.count
          ))
        } else if let text = String(data: content.value, encoding: .utf8) {
          // Inline as text so the file stays greppable — the entire point of JSONL here.
          contents.append(ExportedContent(
            type: content.pasteboardType, encoding: "utf8", text: text,
            base64: nil, blob: nil, byteCount: content.value.count
          ))
        } else {
          contents.append(ExportedContent(
            type: content.pasteboardType, encoding: "base64", text: nil,
            base64: content.value.base64EncodedString(), blob: nil, byteCount: content.value.count
          ))
        }
      }

      var exportedVector: ExportedVector?
      if scope.includeVectors, let vector = try store.vector(for: clipID) {
        let floats = QuantizedVector(values: vector.int8, scale: vector.scale, offset: vector.offset).dequantized()
        exportedVector = ExportedVector(
          kind: vector.kind.rawValue,
          modelVersion: vector.modelVersion,
          prefixVersion: vector.prefixVersion,
          dims: vector.dims,
          values: floats
        )
        modelVersion = vector.modelVersion
        prefixVersion = vector.prefixVersion
        result.vectorsWritten += 1
      }

      let clip = ExportedClip(
        id: record.id,
        firstCopiedAt: iso8601.string(from: record.firstCopiedAt),
        lastCopiedAt: iso8601.string(from: record.lastCopiedAt),
        copyCount: record.copyCount,
        sourceApp: record.sourceAppBundleID,
        pinned: record.pinned,
        tier: record.tier == .hot ? "hot" : "archived",
        title: record.title,
        textClass: record.textClass,
        ocr: try store.ocrText(of: clipID),
        contents: contents,
        vector: exportedVector
      )

      // One line at a time, straight to disk. A hundred thousand clips plus blobs is
      // multiple gigabytes and must never be assembled in memory.
      var line = try encoder.encode(clip)
      line.append(0x0a)
      try handle.write(contentsOf: line)
      result.bytesWritten += Int64(line.count)
      result.clipsWritten += 1

      earliest = min(earliest ?? record.firstCopiedAt, record.firstCopiedAt)
      latest = max(latest ?? record.lastCopiedAt, record.lastCopiedAt)
      onProgress?(index + 1, ids.count)
    }

    try handle.synchronize()

    let manifest = ExportManifest(
      schemaVersion: schemaVersion,
      generatedAt: iso8601.string(from: now),
      application: "deja-vu",
      clipCount: result.clipsWritten,
      blobCount: result.blobsWritten,
      vectorCount: result.vectorsWritten,
      modelVersion: modelVersion,
      prefixVersion: prefixVersion,
      earliestClip: earliest.map(iso8601.string(from:)),
      latestClip: latest.map(iso8601.string(from:)),
      includesImages: scope.includeImages,
      includesVectors: scope.includeVectors,
      warning: """
        This bundle is UNENCRYPTED. It contains the full plaintext of the clipboard history \
        in scope, including anything sensitive that was ever copied. It does not contain any \
        encryption key. Treat it as you would treat the contents themselves.
        """
    )
    let manifestEncoder = JSONEncoder()
    manifestEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try manifestEncoder.encode(manifest).write(to: directory.appendingPathComponent("manifest.json"))

    return result
  }

  private static func clipIDs(in store: ArchiveStore, scope: ExportScope) throws -> [Int64] {
    try store.queue.read { db in
      var conditions: [String] = []
      var bindings: [SQLiteBindable?] = []
      if let range = scope.dateRange {
        conditions.append("last_copied_at BETWEEN ? AND ?")
        bindings.append(range.lowerBound)
        bindings.append(range.upperBound)
      }
      if let tier = scope.tier {
        conditions.append("tier = ?")
        bindings.append(tier.rawValue)
      }
      let whereClause = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
      return try db
        .query("SELECT id FROM clips \(whereClause) ORDER BY last_copied_at ASC;", bindings)
        .compactMap { $0.int("id") }
    }
  }

  private static func extensionFor(_ pasteboardType: String) -> String {
    switch pasteboardType {
    case PasteboardType.png: return ".png"
    case PasteboardType.jpeg: return ".jpg"
    case PasteboardType.tiff: return ".tiff"
    case PasteboardType.heic: return ".heic"
    case PasteboardType.html: return ".html"
    case PasteboardType.rtf: return ".rtf"
    default: return ".bin"
    }
  }

  /// An unencrypted SQLite copy, for people who would rather query their history than grep it.
  ///
  /// `VACUUM INTO` is the obvious tool and the wrong one: on an encrypted database it
  /// produces a copy encrypted under the *same* key, which is not an export at all.
  /// SQLCipher's own `sqlcipher_export` is the documented route — attach a target with an
  /// empty key, and it rewrites every page in the clear.
  ///
  /// The result is the full plaintext history with no key protecting it; it carries the same
  /// warning as the JSONL bundle.
  public static func exportPlainDatabase(from store: ArchiveStore, to url: URL) throws {
    let manager = FileManager.default
    for suffix in ["", "-wal", "-shm"] where manager.fileExists(atPath: url.path + suffix) {
      try manager.removeItem(atPath: url.path + suffix)
    }
    try store.queue.sync { db in
      let attach = try db.prepare("ATTACH DATABASE ? AS plaintext KEY '';")
      try attach.bind([url.path])
      try attach.run()
      do {
        try db.execute("SELECT sqlcipher_export('plaintext');")
        try db.execute("DETACH DATABASE plaintext;")
      } catch {
        try? db.execute("DETACH DATABASE plaintext;")
        throw error
      }
    }
  }
}

// MARK: - Bundle shapes

struct ExportedContent: Codable, Equatable {
  var type: String
  /// One of `utf8`, `base64`, `blob`.
  var encoding: String
  var text: String?
  var base64: String?
  var blob: String?
  var byteCount: Int
}

struct ExportedVector: Codable, Equatable {
  var kind: String
  var modelVersion: String
  var prefixVersion: String
  var dims: Int
  var values: [Float]
}

struct ExportedClip: Codable, Equatable {
  var id: Int64
  var firstCopiedAt: String
  var lastCopiedAt: String
  var copyCount: Int
  var sourceApp: String?
  var pinned: Bool
  var tier: String
  var title: String
  var textClass: String?
  var ocr: String?
  var contents: [ExportedContent]
  var vector: ExportedVector?
}

/// Flags destinations that would quietly upload the bundle.
///
/// Not a guess about intent — plenty of people deliberately keep backups in Dropbox. It is a
/// warning, shown once, because "export succeeded" is a bad moment to discover the file is
/// already replicating.
public enum SyncFolderDetector {
  static let markers = [
    "Library/Mobile Documents",     // iCloud Drive
    "Dropbox",
    "Google Drive",
    "GoogleDrive",
    "OneDrive",
    "Sync.com",
    "pCloud Drive",
    "Box Sync",
    "MEGA"
  ]

  /// Returns the name of the sync service if `url` appears to be inside one.
  public static func syncService(for url: URL) -> String? {
    let path = url.standardizedFileURL.path
    for marker in markers where path.contains(marker) {
      return marker == "Library/Mobile Documents" ? "iCloud Drive" : marker
    }
    return nil
  }

  public static func warning(for url: URL) -> String? {
    guard let service = syncService(for: url) else { return nil }
    return """
      \(url.lastPathComponent) is inside \(service). An unencrypted copy of your clipboard \
      history will be uploaded as soon as it is written, and may be retained there after you \
      delete it locally.
      """
  }
}
