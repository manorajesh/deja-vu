import Foundation

/// A staged copy of Maccy's Core Data store.
///
/// déjà-vu is sandboxed and cannot read another application's container directly — on a
/// current macOS even a shell running as the user is refused. So the flow is: the user quits
/// Maccy (which checkpoints its write-ahead log), copies the store files somewhere ordinary,
/// and points an `NSOpenPanel` at them. Selecting the folder is what grants the sandbox
/// exception; there is no entitlement that would substitute for it.
public struct MaccyImportSource: Sendable {
  public let databaseURL: URL
  /// Core Data writes large attributes to files here rather than inline, when the model
  /// opts into external storage. Not all Maccy versions do, so this may be absent.
  public let externalDataDirectory: URL?
  public let hasWriteAheadLog: Bool

  /// Core Data counts seconds from 2001-01-01, not from the Unix epoch. Every timestamp in
  /// the store is 31 years fast if this is forgotten, which puts the entire imported history
  /// in 1970.
  public static let coreDataEpochOffset: TimeInterval = 978_307_200

  /// Accepts either the `.sqlite` file itself or the folder containing it.
  public static func detect(at url: URL) throws -> MaccyImportSource {
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
      throw MaccyImportError.notFound(url)
    }

    let databaseURL: URL
    if isDirectory.boolValue {
      let candidates = ["Storage.sqlite", "Maccy.sqlite", "default.store"]
      guard let found = candidates
        .map({ url.appendingPathComponent($0) })
        .first(where: { manager.fileExists(atPath: $0.path) }) else {
        throw MaccyImportError.noStoreInFolder(url)
      }
      databaseURL = found
    } else {
      databaseURL = url
    }

    let parent = databaseURL.deletingLastPathComponent()
    let base = databaseURL.deletingPathExtension().lastPathComponent
    let supportDirectory = parent.appendingPathComponent(".\(base)_SUPPORT/_EXTERNAL_DATA")

    return MaccyImportSource(
      databaseURL: databaseURL,
      externalDataDirectory: manager.fileExists(atPath: supportDirectory.path) ? supportDirectory : nil,
      hasWriteAheadLog: manager.fileExists(atPath: databaseURL.path + "-wal")
    )
  }
}

public enum MaccyImportError: Error, CustomStringConvertible {
  case notFound(URL)
  case noStoreInFolder(URL)
  case notAMaccyStore(String)

  public var description: String {
    switch self {
    case .notFound(let url):
      return "Nothing at \(url.path)."
    case .noStoreInFolder(let url):
      return "No Maccy store found in \(url.path). Look for Storage.sqlite in Maccy's Application Support folder."
    case .notAMaccyStore(let detail):
      return "That file does not look like a Maccy history store: \(detail)"
    }
  }
}

public struct MaccyImportPreview: Sendable, Equatable {
  public let clipCount: Int
  public let representationCount: Int
  public let dateRange: ClosedRange<Date>?
  public let hasWriteAheadLog: Bool
  public let pinnedCount: Int
}

public struct MaccyImportResult: Sendable, Equatable {
  public var imported: Int = 0
  public var skippedDuplicates: Int = 0
  public var failed: Int = 0

  public init(imported: Int = 0, skippedDuplicates: Int = 0, failed: Int = 0) {
    self.imported = imported
    self.skippedDuplicates = skippedDuplicates
    self.failed = failed
  }
}

/// Reads Maccy's Core Data store directly.
///
/// Raw SQL against the Z-tables rather than Core Data: the aim is to read a foreign store
/// once, tolerantly, without adopting its object model or letting a schema mismatch become a
/// crash. Everything is read defensively — missing columns and unexpected nulls produce a
/// skipped row, not a failed import.
public enum MaccyImporter {
  public static func preview(_ source: MaccyImportSource) throws -> MaccyImportPreview {
    let connection = try openStaged(source)
    try validate(connection)

    let clipCount = Int(try connection.scalar("SELECT COUNT(*) FROM ZHISTORYITEM;").intValue ?? 0)
    let contentCount = Int(try connection.scalar("SELECT COUNT(*) FROM ZHISTORYITEMCONTENT;").intValue ?? 0)
    let pinnedCount = Int(try connection.scalar("SELECT COUNT(*) FROM ZHISTORYITEM WHERE ZPIN IS NOT NULL;").intValue ?? 0)

    var range: ClosedRange<Date>?
    if let row = try connection.queryOne("SELECT MIN(ZFIRSTCOPIEDAT) AS lo, MAX(ZLASTCOPIEDAT) AS hi FROM ZHISTORYITEM;"),
       let low = row.double("lo"), let high = row.double("hi"), low <= high {
      range = date(fromCoreData: low)...date(fromCoreData: high)
    }

    return MaccyImportPreview(
      clipCount: clipCount,
      representationCount: contentCount,
      dateRange: range,
      hasWriteAheadLog: source.hasWriteAheadLog,
      pinnedCount: pinnedCount
    )
  }

  /// Imports every clip into `store`.
  ///
  /// Imported clips land in the archived tier, not the hot one: they are history, and the
  /// popup should still open showing what the user copied recently rather than something
  /// from two years ago.
  @discardableResult
  public static func `import`(
    _ source: MaccyImportSource,
    into store: ArchiveStore,
    batchSize: Int = 200,
    shouldContinue: () -> Bool = { true },
    onProgress: ((Int, Int) -> Void)? = nil
  ) throws -> MaccyImportResult {
    let connection = try openStaged(source)
    try validate(connection)

    let total = Int(try connection.scalar("SELECT COUNT(*) FROM ZHISTORYITEM;").intValue ?? 0)
    var result = MaccyImportResult()
    var offset = 0

    while offset < total, shouldContinue() {
      let rows = try connection.query(
        """
        SELECT Z_PK, ZAPPLICATION, ZFIRSTCOPIEDAT, ZLASTCOPIEDAT, ZNUMBEROFCOPIES, ZPIN, ZTITLE
        FROM ZHISTORYITEM ORDER BY Z_PK LIMIT ? OFFSET ?;
        """,
        [batchSize, offset]
      )
      guard !rows.isEmpty else { break }

      for row in rows {
        guard let primaryKey = row.int("Z_PK") else {
          result.failed += 1
          continue
        }
        do {
          let contents = try representations(for: primaryKey, connection: connection, source: source)
          guard !contents.isEmpty else {
            result.failed += 1
            continue
          }

          let plainText = contents
            .first { $0.pasteboardType == PasteboardType.string }
            .flatMap { String(data: $0.value, encoding: .utf8) }
          if let plainText, !plainText.isEmpty,
             try store.clip(matchingContentHash: ContentCipher.digest(Data(plainText.utf8))) != nil {
            result.skippedDuplicates += 1
            continue
          }

          let first = date(fromCoreData: row.double("ZFIRSTCOPIEDAT") ?? 0)
          let last = date(fromCoreData: row.double("ZLASTCOPIEDAT") ?? row.double("ZFIRSTCOPIEDAT") ?? 0)
          let clipID = try store.insert(NewClip(
            contents: contents,
            sourceAppBundleID: row.string("ZAPPLICATION"),
            title: row.string("ZTITLE") ?? "",
            firstCopiedAt: first,
            lastCopiedAt: last,
            pinned: row.string("ZPIN") != nil,
            tier: .archived
          ))
          if let copies = row.int("ZNUMBEROFCOPIES"), copies > 1 {
            try store.queue.write { try $0.run("UPDATE clips SET copy_count = ? WHERE id = ?;", [copies, clipID]) }
          }
          result.imported += 1
        } catch {
          result.failed += 1
        }
      }

      offset += rows.count
      onProgress?(offset, total)
    }
    return result
  }

  // MARK: - Internals

  /// Opens the staged copy read-write.
  ///
  /// Counter-intuitive but deliberate: a read-only open cannot replay a write-ahead log, and
  /// the newest clips are exactly the ones still sitting in it. Opening read-write lets
  /// SQLite recover the WAL so nothing recent is silently missing. This is safe precisely
  /// because it is a *copy* — the wizard tells the user to stage the files, and the original
  /// store is never opened at all.
  private static func openStaged(_ source: MaccyImportSource) throws -> SQLiteConnection {
    // No key: Maccy's store is not encrypted.
    try SQLiteConnection(path: source.databaseURL.path, key: nil)
  }

  private static func validate(_ connection: SQLiteConnection) throws {
    let tables = try connection
      .query("SELECT name FROM sqlite_master WHERE type = 'table';")
      .compactMap { $0.string("name") }
    guard tables.contains("ZHISTORYITEM") else {
      throw MaccyImportError.notAMaccyStore("no ZHISTORYITEM table (found \(tables.count) tables)")
    }
    guard tables.contains("ZHISTORYITEMCONTENT") else {
      throw MaccyImportError.notAMaccyStore("no ZHISTORYITEMCONTENT table")
    }
  }

  private static func representations(
    for itemPrimaryKey: Int64,
    connection: SQLiteConnection,
    source: MaccyImportSource
  ) throws -> [ClipContent] {
    var contents: [ClipContent] = []
    try connection.queryEach(
      "SELECT ZTYPE, ZVALUE FROM ZHISTORYITEMCONTENT WHERE ZITEM = ?;",
      [itemPrimaryKey]
    ) { row in
      guard let type = row.string("ZTYPE") else { return }
      guard let value = resolve(row["ZVALUE"], source: source) else { return }
      contents.append(ClipContent(pasteboardType: type, value: value))
    }
    return contents
  }

  /// Resolves a possibly-external binary attribute.
  ///
  /// When Core Data's external storage is enabled, the column holds a reference to a file in
  /// `.<name>_SUPPORT/_EXTERNAL_DATA/` rather than the bytes themselves. Missing this turns
  /// every large image in the imported history into a 36-byte filename.
  private static func resolve(_ value: SQLiteValue, source: MaccyImportSource) -> Data? {
    guard let data = value.dataValue, !data.isEmpty else { return nil }
    guard let directory = source.externalDataDirectory else { return data }
    // An external reference is a short ASCII filename, never real payload bytes.
    guard data.count <= 128,
          let name = String(data: data, encoding: .utf8),
          !name.contains("/"),
          name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
      return data
    }
    let external = directory.appendingPathComponent(name)
    guard let bytes = try? Data(contentsOf: external) else { return data }
    return bytes
  }

  static func date(fromCoreData interval: Double) -> Date {
    Date(timeIntervalSince1970: interval + MaccyImportSource.coreDataEpochOffset)
  }
}
