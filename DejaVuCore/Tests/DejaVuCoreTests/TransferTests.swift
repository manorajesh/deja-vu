import Foundation
import Testing
@testable import DejaVuCore

private func text(_ string: String) -> ClipContent {
  ClipContent(pasteboardType: PasteboardType.string, value: Data(string.utf8))
}

/// Builds a store shaped like Maccy's Core Data output, so the importer is tested against
/// the Z-table conventions rather than against itself.
private func makeMaccyFixture(
  at directory: URL,
  externalBlob: Data? = nil
) throws -> URL {
  let dbURL = directory.appendingPathComponent("Storage.sqlite")
  let connection = try SQLiteConnection(path: dbURL.path, key: nil)
  try connection.execute("""
    CREATE TABLE ZHISTORYITEM (
      Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
      ZNUMBEROFCOPIES INTEGER, ZFIRSTCOPIEDAT TIMESTAMP, ZLASTCOPIEDAT TIMESTAMP,
      ZAPPLICATION VARCHAR, ZPIN VARCHAR, ZTITLE VARCHAR
    );
    CREATE TABLE ZHISTORYITEMCONTENT (
      Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
      ZITEM INTEGER, ZTYPE VARCHAR, ZVALUE BLOB
    );
    """)

  // 2024-03-01T00:00:00Z expressed the way Core Data stores it: seconds since 2001-01-01.
  let coreDataNow = Date(timeIntervalSince1970: 1_709_251_200).timeIntervalSince1970 - 978_307_200
  try connection.run(
    "INSERT INTO ZHISTORYITEM (Z_PK, ZNUMBEROFCOPIES, ZFIRSTCOPIEDAT, ZLASTCOPIEDAT, ZAPPLICATION, ZPIN, ZTITLE) VALUES (?,?,?,?,?,?,?);",
    [1, 3, coreDataNow, coreDataNow + 60, "com.apple.Safari", "a", "pinned safari clip"]
  )
  try connection.run(
    "INSERT INTO ZHISTORYITEM (Z_PK, ZNUMBEROFCOPIES, ZFIRSTCOPIEDAT, ZLASTCOPIEDAT, ZAPPLICATION, ZPIN, ZTITLE) VALUES (?,?,?,?,?,?,?);",
    [2, 1, coreDataNow + 120, coreDataNow + 120, "com.apple.dt.Xcode", nil as String?, "an xcode clip"]
  )
  try connection.run("INSERT INTO ZHISTORYITEMCONTENT (Z_PK, ZITEM, ZTYPE, ZVALUE) VALUES (?,?,?,?);",
                     [1, 1, PasteboardType.string, Data("pinned safari clip".utf8)])
  try connection.run("INSERT INTO ZHISTORYITEMCONTENT (Z_PK, ZITEM, ZTYPE, ZVALUE) VALUES (?,?,?,?);",
                     [2, 1, PasteboardType.html, Data("<p>pinned safari clip</p>".utf8)])
  try connection.run("INSERT INTO ZHISTORYITEMCONTENT (Z_PK, ZITEM, ZTYPE, ZVALUE) VALUES (?,?,?,?);",
                     [3, 2, PasteboardType.string, Data("an xcode clip".utf8)])

  if let externalBlob {
    // Core Data's external storage: the column holds a filename, the bytes live beside it.
    let support = directory.appendingPathComponent(".Storage_SUPPORT/_EXTERNAL_DATA")
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    let name = "A1B2C3D4-EXTERNAL-BLOB"
    try externalBlob.write(to: support.appendingPathComponent(name))
    try connection.run("INSERT INTO ZHISTORYITEMCONTENT (Z_PK, ZITEM, ZTYPE, ZVALUE) VALUES (?,?,?,?);",
                       [4, 2, PasteboardType.png, Data(name.utf8)])
  }
  return dbURL
}

@Suite("Maccy import")
struct MaccyImportTests {
  @Test("Core Data timestamps are shifted out of 1970")
  func coreDataEpoch() {
    // 0 in Core Data's clock is 2001-01-01, not 1970-01-01.
    #expect(MaccyImporter.date(fromCoreData: 0) == Date(timeIntervalSince1970: 978_307_200))
    let march = MaccyImporter.date(fromCoreData: 1_709_251_200 - 978_307_200)
    #expect(march == Date(timeIntervalSince1970: 1_709_251_200))
  }

  @Test("detects a store from either the file or its folder")
  func detection() throws {
    let dir = TempDirectory()
    let dbURL = try makeMaccyFixture(at: dir.url)
    #expect(try MaccyImportSource.detect(at: dbURL).databaseURL == dbURL)
    #expect(try MaccyImportSource.detect(at: dir.url).databaseURL == dbURL)
    #expect(throws: MaccyImportError.self) { _ = try MaccyImportSource.detect(at: dir.url.appendingPathComponent("nope")) }
  }

  @Test("rejects a database that is not a Maccy store")
  func rejectsForeignDatabase() throws {
    let dir = TempDirectory()
    let path = dir.path("Storage.sqlite")
    let connection = try SQLiteConnection(path: path, key: nil)
    try connection.execute("CREATE TABLE unrelated (x);")
    let source = try MaccyImportSource.detect(at: URL(fileURLWithPath: path))
    #expect(throws: MaccyImportError.self) { _ = try MaccyImporter.preview(source) }
  }

  @Test("previews the store without importing it")
  func preview() throws {
    let dir = TempDirectory()
    _ = try makeMaccyFixture(at: dir.url)
    let preview = try MaccyImporter.preview(try MaccyImportSource.detect(at: dir.url))
    #expect(preview.clipCount == 2)
    #expect(preview.representationCount == 3)
    #expect(preview.pinnedCount == 1)
    #expect(preview.dateRange?.lowerBound == Date(timeIntervalSince1970: 1_709_251_200))
  }

  @Test("imports clips with their metadata, into the archived tier")
  func importsClips() throws {
    let dir = TempDirectory()
    let archiveDir = TempDirectory()
    _ = try makeMaccyFixture(at: dir.url)
    let store = try ArchiveStore(directory: archiveDir.url, keyStore: InMemoryKeyStore())

    let result = try MaccyImporter.import(try MaccyImportSource.detect(at: dir.url), into: store)
    #expect(result.imported == 2)
    #expect(result.failed == 0)
    #expect(try store.clipCount() == 2)
    // Imported history is history: it must not push recent clips out of the popup.
    #expect(try store.clipCount(tier: .hot) == 0)

    let clips = try store.recentClips(limit: 10, tier: nil)
    let safari = try #require(clips.first { $0.title == "pinned safari clip" })
    #expect(safari.pinned)
    #expect(safari.copyCount == 3)
    #expect(safari.sourceAppBundleID == "com.apple.Safari")
    #expect(safari.firstCopiedAt == Date(timeIntervalSince1970: 1_709_251_200))
    // Both representations came across.
    #expect(Set(try store.contentTypes(of: safari.id)) == [PasteboardType.string, PasteboardType.html])
    // And it is searchable straight away.
    #expect(try store.search("safari").count == 1)
  }

  @Test("resolves externally-stored blobs instead of importing the filename")
  func resolvesExternalData() throws {
    let dir = TempDirectory()
    let archiveDir = TempDirectory()
    let payload = Data((0..<120_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    _ = try makeMaccyFixture(at: dir.url, externalBlob: payload)
    let store = try ArchiveStore(directory: archiveDir.url, keyStore: InMemoryKeyStore())

    _ = try MaccyImporter.import(try MaccyImportSource.detect(at: dir.url), into: store)
    let xcode = try #require(try store.recentClips(limit: 10, tier: nil).first { $0.title == "an xcode clip" })
    // The real bytes, not the 22-byte filename that was in the column.
    #expect(try store.content(of: xcode.id, type: PasteboardType.png) == payload)
  }

  @Test("importing twice does not duplicate clips")
  func importIsIdempotentOnText() throws {
    let dir = TempDirectory()
    let archiveDir = TempDirectory()
    _ = try makeMaccyFixture(at: dir.url)
    let store = try ArchiveStore(directory: archiveDir.url, keyStore: InMemoryKeyStore())
    let source = try MaccyImportSource.detect(at: dir.url)

    _ = try MaccyImporter.import(source, into: store)
    let second = try MaccyImporter.import(source, into: store)
    #expect(second.imported == 0)
    #expect(second.skippedDuplicates == 2)
    #expect(try store.clipCount() == 2)
  }
}

@Suite("Export")
struct ExportTests {
  private func populated(_ dir: TempDirectory) throws -> ArchiveStore {
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    _ = try store.insert(NewClip(
      contents: [text("a note about the quarterly report"),
                 ClipContent(pasteboardType: PasteboardType.html, value: Data("<b>note</b>".utf8))],
      sourceAppBundleID: "com.apple.Notes", title: "a note about the quarterly report",
      firstCopiedAt: base, lastCopiedAt: base, pinned: true
    ))
    _ = try store.insert(NewClip(
      contents: [ClipContent(pasteboardType: PasteboardType.png, value: makePNG(width: 300, height: 200))],
      sourceAppBundleID: "com.apple.Preview", title: "",
      firstCopiedAt: base.addingTimeInterval(100), lastCopiedAt: base.addingTimeInterval(100),
      tier: .archived, ocrText: "invoice total 42"
    ))
    return store
  }

  @Test("writes a self-describing bundle with a manifest, JSONL and blobs")
  func writesBundle() throws {
    let dir = TempDirectory()
    let out = TempDirectory()
    let store = try populated(dir)

    let result = try Exporter.export(from: store, to: out.url)
    let bundle = try #require(result.directory)
    #expect(result.clipsWritten == 2)
    #expect(result.blobsWritten == 1)

    let manifest = try BundleImporter.manifest(at: bundle)
    #expect(manifest.clipCount == 2)
    #expect(manifest.schemaVersion == Exporter.schemaVersion)
    #expect(manifest.warning.contains("UNENCRYPTED"))
    // Timestamps are ISO 8601 UTC.
    #expect(manifest.earliestClip?.hasSuffix("Z") == true)

    // One JSON object per line, greppable.
    let lines = try String(contentsOf: bundle.appendingPathComponent("clips.jsonl"), encoding: .utf8)
      .split(separator: "\n")
    #expect(lines.count == 2)
    #expect(lines.contains { $0.contains("quarterly report") })
    #expect(FileManager.default.fileExists(atPath: bundle.appendingPathComponent("blobs").path))
  }

  @Test("the scope selector actually restricts what is written")
  func scopeIsHonoured() throws {
    let dir = TempDirectory()
    let out = TempDirectory()
    let store = try populated(dir)

    let noImages = try Exporter.export(from: store, to: out.url, scope: ExportScope(includeImages: false))
    #expect(noImages.blobsWritten == 0)

    let hotOnly = try Exporter.export(from: store, to: out.url, scope: ExportScope(tier: .hot),
                                      now: Date(timeIntervalSince1970: 1))
    #expect(hotOnly.clipsWritten == 1)
  }

  @Test("a bundle round-trips back through the importer")
  func roundTrip() throws {
    let source = TempDirectory()
    let out = TempDirectory()
    let destination = TempDirectory()
    let original = try populated(source)
    let bundle = try #require(try Exporter.export(from: original, to: out.url).directory)

    let restored = try ArchiveStore(directory: destination.url, keyStore: InMemoryKeyStore())
    let result = try BundleImporter.import(from: bundle, into: restored)
    #expect(result.imported == 2)
    #expect(result.failed == 0)

    let clips = try restored.recentClips(limit: 10, tier: nil).sorted { $0.lastCopiedAt < $1.lastCopiedAt }
    #expect(clips.count == 2)
    #expect(clips[0].title == "a note about the quarterly report")
    #expect(clips[0].pinned)
    #expect(clips[0].sourceAppBundleID == "com.apple.Notes")
    #expect(clips[0].firstCopiedAt.timeIntervalSince1970 == 1_700_000_000)
    #expect(clips[1].tier == .archived)

    // Content survives byte for byte, in both directions.
    #expect(try restored.content(of: clips[0].id, type: PasteboardType.string)
            == Data("a note about the quarterly report".utf8))
    #expect(try restored.content(of: clips[1].id, type: PasteboardType.png)
            == (try original.content(of: clips[1].id, type: PasteboardType.png)))
    #expect(try restored.ocrText(of: clips[1].id) == "invoice total 42")
    // And the restored archive is searchable, including by recognised text.
    #expect(try restored.search("invoice").count == 1)
  }

  @Test("vectors are exported and restored when asked for")
  func vectorRoundTrip() async throws {
    let source = TempDirectory()
    let out = TempDirectory()
    let destination = TempDirectory()
    let original = try populated(source)
    _ = try await EmbeddingPipeline(store: original, embedder: HashingEmbedder()).drain()

    let bundle = try #require(
      try Exporter.export(from: original, to: out.url, scope: ExportScope(includeVectors: true)).directory
    )
    #expect(try BundleImporter.manifest(at: bundle).vectorCount > 0)

    let restored = try ArchiveStore(directory: destination.url, keyStore: InMemoryKeyStore())
    _ = try BundleImporter.import(from: bundle, into: restored)
    #expect(try restored.allVectors().count == (try original.allVectors().count))
  }

  @Test("an unencrypted SQLite copy can be opened without a key")
  func plainDatabaseCopy() throws {
    let dir = TempDirectory()
    let out = TempDirectory()
    let store = try populated(dir)
    let copyURL = URL(fileURLWithPath: out.path("history-plain.sqlite"))
    try Exporter.exportPlainDatabase(from: store, to: copyURL)

    let plain = try SQLiteConnection(path: copyURL.path, key: nil)
    #expect(try plain.scalar("SELECT COUNT(*) FROM clips;").intValue == 2)
  }

  @Test("a destination inside a sync folder is flagged")
  func syncFolderWarning() {
    let home = FileManager.default.homeDirectoryForCurrentUser
    #expect(SyncFolderDetector.syncService(for: home.appendingPathComponent("Dropbox/backups")) == "Dropbox")
    #expect(SyncFolderDetector.syncService(for: home.appendingPathComponent("Library/Mobile Documents/x")) == "iCloud Drive")
    #expect(SyncFolderDetector.syncService(for: home.appendingPathComponent("Documents")) == nil)
    #expect(SyncFolderDetector.warning(for: home.appendingPathComponent("Dropbox/x"))?.contains("Dropbox") == true)
  }
}
