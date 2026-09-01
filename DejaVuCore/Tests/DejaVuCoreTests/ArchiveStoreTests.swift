import Foundation
import Testing
@testable import DejaVuCore

private func makeStore(_ dir: TempDirectory) throws -> ArchiveStore {
  try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
}

private func text(_ string: String) -> ClipContent {
  ClipContent(pasteboardType: PasteboardType.string, value: Data(string.utf8))
}

/// Big enough to cross the blob threshold, and incompressible so the test measures blob
/// behaviour rather than the compressor's.
private func randomImage(seed: UInt64, bytes: Int = 200_000) -> Data {
  var state = seed &* 6_364_136_223_846_793_005 &+ 1
  var out = Data(capacity: bytes)
  for _ in 0..<bytes {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    out.append(UInt8(truncatingIfNeeded: state >> 33))
  }
  return out
}

@Suite("Archive store")
struct ArchiveStoreTests {
  @Test("round-trips a clip's contents through encryption and compression")
  func insertAndRead() throws {
    let dir = TempDirectory()
    let store = try makeStore(dir)
    let html = Data(String(repeating: "<div class=\"x\">hello</div>", count: 400).utf8)
    let id = try store.insert(NewClip(
      contents: [text("hello world"), ClipContent(pasteboardType: PasteboardType.html, value: html)],
      sourceAppBundleID: "com.apple.Safari",
      title: "hello world"
    ))

    let contents = try store.contents(of: id)
    #expect(contents.count == 2)
    #expect(contents.first { $0.pasteboardType == PasteboardType.string }?.value == Data("hello world".utf8))
    #expect(contents.first { $0.pasteboardType == PasteboardType.html }?.value == html)

    let record = try #require(try store.clip(id: id))
    #expect(record.sourceAppBundleID == "com.apple.Safari")
    #expect(record.copyCount == 1)
    #expect(record.tier == .hot)
    #expect(record.contentHash == ContentCipher.digest(Data("hello world".utf8)))
  }

  @Test("markup is compressed, and the compression is recorded")
  func markupIsCompressed() throws {
    let dir = TempDirectory()
    let store = try makeStore(dir)
    let html = Data(String(repeating: "<div class=\"row\"><span>value</span></div>", count: 500).utf8)
    let id = try store.insert(NewClip(contents: [ClipContent(pasteboardType: PasteboardType.html, value: html)]))

    let row = try #require(try store.queue.read {
      try $0.queryOne("SELECT compression, LENGTH(value_ref) AS stored, byte_count FROM clip_contents WHERE clip_id = ?;", [id])
    })
    #expect(row.int("compression") == Int64(CompressionAlgorithm.lzfse.rawValue))
    #expect(row.int("byte_count") == Int64(html.count))
    // Stored ciphertext must be materially smaller than the plaintext it came from.
    #expect((row.int("stored") ?? .max) < Int64(html.count) / 2)
    // ...and still decode exactly.
    #expect(try store.content(of: id, type: PasteboardType.html) == html)
  }

  @Test("the same image copied twice is stored once and shared")
  func blobsAreDeduplicated() throws {
    let dir = TempDirectory()
    let store = try makeStore(dir)
    let image = randomImage(seed: 1)

    let first = try store.insert(NewClip(contents: [text("shot"), ClipContent(pasteboardType: PasteboardType.png, value: image)]))
    let second = try store.insert(NewClip(contents: [text("shot again"), ClipContent(pasteboardType: PasteboardType.png, value: image)]))

    let digest = ContentCipher.digest(image)
    let (blobCount, references) = try store.queue.read { db in
      (try BlobStore.count(in: db), try BlobStore.referenceCount(digest, in: db))
    }
    #expect(blobCount == 1)
    #expect(references == 2)
    #expect(try store.content(of: first, type: PasteboardType.png) == image)
    #expect(try store.content(of: second, type: PasteboardType.png) == image)
  }

  @Test("a shared blob survives until its last referencing clip is deleted")
  func blobOutlivesFirstDelete() throws {
    let dir = TempDirectory()
    let store = try makeStore(dir)
    let image = randomImage(seed: 2)
    let digest = ContentCipher.digest(image)

    let first = try store.insert(NewClip(contents: [ClipContent(pasteboardType: PasteboardType.png, value: image)]))
    let second = try store.insert(NewClip(contents: [ClipContent(pasteboardType: PasteboardType.png, value: image)]))

    #expect(try store.delete(clipID: first))
    let afterFirst = try store.queue.read { db in
      (try BlobStore.referenceCount(digest, in: db), try BlobStore.count(in: db))
    }
    #expect(afterFirst == (1, 1))
    // The surviving clip still reads correctly.
    #expect(try store.content(of: second, type: PasteboardType.png) == image)

    #expect(try store.delete(clipID: second))
    #expect(try store.queue.read { try BlobStore.count(in: $0) } == 0)
  }

  @Test("deleting a clip destroys its key and leaves no plaintext on disk")
  func deleteShredsContent() throws {
    let dir = TempDirectory()
    let store = try makeStore(dir)
    let secret = "the-launch-code-is-hunter2"
    let id = try store.insert(NewClip(contents: [text(secret)], title: secret))

    #expect(try store.clip(id: id) != nil)
    #expect(try store.delete(clipID: id))
    #expect(try store.clip(id: id) == nil)
    #expect(try store.clipCount() == 0)

    // No row, no key, no index entry.
    let leftovers = try store.queue.read { db in
      (
        try db.scalar("SELECT COUNT(*) FROM clip_contents WHERE clip_id = ?;", [id]).intValue ?? -1,
        try db.scalar("SELECT COUNT(*) FROM clip_fts WHERE rowid = ?;", [id]).intValue ?? -1
      )
    }
    #expect(leftovers == (0, 0))

    // And the plaintext is nowhere in the files, encrypted or not.
    for name in ["Archive.sqlite", "Archive.sqlite-wal"] {
      let url = dir.url.appendingPathComponent(name)
      guard let raw = try? Data(contentsOf: url) else { continue }
      #expect(raw.range(of: Data(secret.utf8)) == nil, "plaintext found in \(name)")
    }
  }

  @Test("reading a clip whose key was destroyed fails loudly rather than returning nothing")
  func destroyedKeyIsReportedHonestly() throws {
    let dir = TempDirectory()
    let store = try makeStore(dir)
    let id = try store.insert(NewClip(contents: [text("payload")]))
    // Simulate an interrupted delete: key gone, row still present.
    try store.queue.write { try $0.run("UPDATE clips SET content_key = NULL WHERE id = ?;", [id]) }

    #expect(throws: ContentCipherError.self) { _ = try store.contents(of: id) }
  }

  @Test("clear keeps pinned clips; clear-all does not")
  func clearRespectsPins() throws {
    let dir = TempDirectory()
    let store = try makeStore(dir)
    let kept = try store.insert(NewClip(contents: [text("pinned")], pinned: true))
    _ = try store.insert(NewClip(contents: [text("transient a")]))
    _ = try store.insert(NewClip(contents: [text("transient b")]))

    #expect(try store.deleteAll() == 2)
    #expect(try store.clipCount() == 1)
    #expect(try store.clip(id: kept) != nil)

    #expect(try store.deleteAll(includingPinned: true) == 1)
    #expect(try store.clipCount() == 0)
  }

  @Test("recent clips come back newest first and respect the tier filter")
  func recencyAndTiers() throws {
    let dir = TempDirectory()
    let store = try makeStore(dir)
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    for index in 0..<5 {
      _ = try store.insert(NewClip(
        contents: [text("clip \(index)")],
        title: "clip \(index)",
        firstCopiedAt: base.addingTimeInterval(Double(index)),
        lastCopiedAt: base.addingTimeInterval(Double(index)),
        tier: index < 2 ? .archived : .hot
      ))
    }

    let hot = try store.recentClips(limit: 10)
    #expect(hot.map(\.title) == ["clip 4", "clip 3", "clip 2"])
    let all = try store.recentClips(limit: 10, tier: nil)
    #expect(all.count == 5)
    #expect(all.first?.title == "clip 4")
    #expect(try store.clipCount(tier: .archived) == 2)
  }

  @Test("a repeat copy bumps the count and recency without touching content")
  func repeatCopy() throws {
    let dir = TempDirectory()
    let store = try makeStore(dir)
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let id = try store.insert(NewClip(contents: [text("dup")], firstCopiedAt: base, lastCopiedAt: base))
    try store.recordRepeatCopy(clipID: id, at: base.addingTimeInterval(60))

    let record = try #require(try store.clip(id: id))
    #expect(record.copyCount == 2)
    #expect(record.lastCopiedAt == base.addingTimeInterval(60))
    #expect(record.firstCopiedAt == base)
    #expect(try store.content(of: id, type: PasteboardType.string) == Data("dup".utf8))
  }

  @Test("the archive survives being closed and reopened with the same keys")
  func reopensWithSameKeys() throws {
    let dir = TempDirectory()
    let keyStore = InMemoryKeyStore()
    var id: Int64 = 0
    do {
      let store = try ArchiveStore(directory: dir.url, keyStore: keyStore)
      id = try store.insert(NewClip(contents: [text("persisted")], title: "persisted"))
    }
    let reopened = try ArchiveStore(directory: dir.url, keyStore: keyStore)
    #expect(try reopened.content(of: id, type: PasteboardType.string) == Data("persisted".utf8))
    // Reopening must not re-run migrations.
    #expect(try ArchiveSchema.migrator().migrate(reopened.queue).isEmpty)
  }

  @Test("an existing archive with a missing key fails loudly instead of minting a new one")
  func missingKeyForExistingArchiveIsReported() throws {
    // Exactly the shape of a real bug this caught: the keychain read said "no key" while an
    // archive sat on disk, so every launch minted a fresh key and the archive could never be
    // decrypted again. Failing here is the only safe outcome.
    let dir = TempDirectory()
    let keyStore = InMemoryKeyStore()
    do {
      let store = try ArchiveStore(directory: dir.url, keyStore: keyStore)
      _ = try store.insert(NewClip(contents: [text("irreplaceable")]))
    }
    // Simulate the key going missing: a keychain reset, or a re-signed binary.
    try keyStore.deleteKey(named: ArchiveStore.mainKeyName)

    var thrown: Error?
    do {
      _ = try ArchiveStore(directory: dir.url, keyStore: keyStore)
    } catch {
      thrown = error
    }
    guard case .some(ArchiveError.keyMissingForExistingArchive) = thrown as? ArchiveError else {
      Issue.record("expected keyMissingForExistingArchive, got \(String(describing: thrown))")
      return
    }
  }

  @Test("loadOrCreateKey reports whether it had to mint a key")
  func loadOrCreateKeyReportsCreation() throws {
    let keyStore = InMemoryKeyStore()
    let first = try keyStore.loadOrCreateKey(named: "probe")
    #expect(first.wasCreated)
    let second = try keyStore.loadOrCreateKey(named: "probe")
    #expect(!second.wasCreated)
    #expect(second.key == first.key)
  }

  @Test("a different key cannot open the archive")
  func archiveIsUnreadableWithoutItsKeys() throws {
    let dir = TempDirectory()
    do {
      let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
      _ = try store.insert(NewClip(contents: [text("private")]))
    }
    // A fresh in-memory key store mints different keys — as would another machine.
    #expect(throws: (any Error).self) {
      _ = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    }
  }
}
