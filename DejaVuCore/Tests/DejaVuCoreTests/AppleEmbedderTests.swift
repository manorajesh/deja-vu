import AppKit
import Foundation
import Testing
@testable import DejaVuCore

private func text(_ string: String) -> ClipContent {
  ClipContent(pasteboardType: PasteboardType.string, value: Data(string.utf8))
}

private func dot(_ lhs: [Float], _ rhs: [Float]) -> Float {
  zip(lhs, rhs).reduce(0) { $0 + $1.0 * $1.1 }
}

/// A PNG of some text, or of a flat colour field with a gradient.
private func png(text: String? = nil, hue: CGFloat = 0.6, size: CGSize = CGSize(width: 480, height: 240)) -> Data {
  let image = NSImage(size: size)
  image.lockFocus()
  if let text {
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    (text as NSString).draw(
      in: NSRect(x: 16, y: 16, width: size.width - 32, height: size.height - 32),
      withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 16, weight: .regular)]
    )
  } else {
    let gradient = NSGradient(
      starting: NSColor(hue: hue, saturation: 0.8, brightness: 0.3, alpha: 1),
      ending: NSColor(hue: hue, saturation: 0.5, brightness: 0.95, alpha: 1)
    )
    gradient?.draw(in: NSRect(origin: .zero, size: size), angle: 90)
  }
  image.unlockFocus()
  let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
  return rep.representation(using: .png, properties: [:])!
}

@Suite("Apple embedders")
struct AppleEmbedderTests {
  @Test("the sentence model captures meaning, not just shared words")
  func sentenceModelIsSemantic() throws {
    let embedder = try #require(AppleSentenceEmbedder())
    #expect(embedder.dimensions > 0)
    #expect(embedder.modelVersion.hasPrefix("apple-nl-sentence-en"))

    let vectors = try embedder.embedDocuments([
      "My cat sleeps on the sofa all day",
      "The kitten naps on the couch",
      "Quarterly revenue grew by 12 percent"
    ])
    // No words in common, and still closer to each other than to the unrelated sentence.
    #expect(dot(vectors[0], vectors[1]) > dot(vectors[0], vectors[2]) + 0.2)
    #expect(dot(vectors[0], vectors[1]) >= embedder.similarityFloor)
    #expect(dot(vectors[0], vectors[2]) < embedder.similarityFloor)
  }

  @Test("results are unit length, and queries share the documents' space")
  func normalisedAndPrefixInsensitive() throws {
    let embedder = try #require(AppleSentenceEmbedder())
    let document = try embedder.embedDocuments(["certificate verify failed"])[0]
    let query = try embedder.embedQuery("certificate verify failed")
    #expect(abs(dot(document, document) - 1) < 0.001)
    #expect(dot(document, query) > 0.999)
  }

  @Test("an unrepresentable text fails alone rather than failing its batch")
  func emptyTextDoesNotPoisonBatch() throws {
    let embedder = try #require(AppleSentenceEmbedder())
    let vectors = try embedder.embed(["   ", "a perfectly ordinary sentence"])
    #expect(vectors.count == 2)
    #expect(vectors[0].isEmpty)
    #expect(!vectors[1].isEmpty)
  }

  @Test("very long text is embedded from its opening")
  func longTextIsClipped() throws {
    let embedder = try #require(AppleSentenceEmbedder())
    let long = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 2_000)
    let vector = try embedder.embed([long])[0]
    #expect(vector.count == embedder.dimensions)
  }

  @Test("feature prints put look-alike images together and text screenshots apart from photos")
  func featurePrints() throws {
    let embedder = VisionFeaturePrintEmbedder()
    let blue1 = try #require(try embedder.embed(imageData: png(hue: 0.6)))
    let blue2 = try #require(try embedder.embed(imageData: png(hue: 0.62)))
    let screenshot = try #require(try embedder.embed(imageData: png(text: "TypeError: x is not a function")))
    #expect(blue1.count == 768)
    #expect(dot(blue1, blue2) > embedder.similarityFloor)
    #expect(dot(blue1, screenshot) < embedder.similarityFloor)
    #expect(try embedder.embed(imageData: Data("not an image".utf8)) == nil)
  }

  @Test("the visual pass embeds images and settles text-only clips without decrypting them")
  func visualPass() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let image = try store.insert(NewClip(contents: [ClipContent(pasteboardType: PasteboardType.png, value: png(hue: 0.3))]))
    let plain = try store.insert(NewClip(contents: [text("just words")]))

    let result = try store.processVisualBatch(embedder: VisionFeaturePrintEmbedder())
    #expect(result.embedded == 1)
    #expect(try store.vector(for: image, kind: .visual)?.dims == 768)
    #expect(try store.vector(for: plain, kind: .visual) == nil)
    #expect(try store.pendingVisualCount() == 0)
  }
}

@Suite("Re-copying")
struct RecopyTests {
  @Test("re-copying an archived clip revives the same row instead of adding a second one")
  func recopyKeepsIdentity() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let first = Date(timeIntervalSince1970: 1_000)
    let id = try store.insert(NewClip(
      contents: [text("hello"), ClipContent(pasteboardType: PasteboardType.html, value: Data("<b>hello</b>".utf8))],
      title: "hello", firstCopiedAt: first, lastCopiedAt: first, tier: .archived
    ))
    try store.setLayoutPoint(LayoutPoint(x: 3, y: 4), clipID: id, version: 1)

    let later = Date(timeIntervalSince1970: 9_000)
    let revived = try #require(try store.recopy(
      clipID: id, at: later, sourceAppBundleID: "com.example.app", title: nil, contents: [text("hello")]
    ))
    #expect(revived.id == id)
    #expect(revived.tier == .hot)
    #expect(revived.copyCount == 2)
    #expect(revived.firstCopiedAt == first)
    #expect(revived.lastCopiedAt == later)
    #expect(revived.title == "hello")
    #expect(revived.sourceAppBundleID == "com.example.app")
    #expect(try store.contentTypes(of: id) == [PasteboardType.string])
    #expect(try store.layout()[id] == LayoutPoint(x: 3, y: 4))
    #expect(try store.clipCount() == 1)
  }

  @Test("replacing contents keeps a blob shared with the new copy alive")
  func recopySharedBlob() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let big = Data(repeating: 7, count: ArchiveStore.blobThreshold + 10)
    let id = try store.insert(NewClip(contents: [ClipContent(pasteboardType: PasteboardType.png, value: big), text("x")]))
    try store.recopy(clipID: id, at: Date(), sourceAppBundleID: nil, title: nil,
                     contents: [ClipContent(pasteboardType: PasteboardType.png, value: big), text("x")])
    #expect(try store.content(of: id, type: PasteboardType.png) == big)
  }
}

@Suite("Graph sources")
struct GraphSourceTests {
  @Test("a clip with no vector is placed beside the clips copied around it")
  func temporalAnchoring() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let base = Date(timeIntervalSince1970: 100_000)
    let embedder = HashingEmbedder()

    var ids: [Int64] = []
    for (offset, body) in ["kubernetes pod crashloop", "kubectl describe pod web", "kubectl logs web-1"].enumerated() {
      ids.append(try store.insert(NewClip(contents: [text(body)], lastCopiedAt: base.addingTimeInterval(Double(offset) * 60))))
    }
    // Copied in the middle of that, and never embedded.
    let uuid = try store.insert(NewClip(
      contents: [text("3f2a9c1e-8b7d-4e6f-9a0b-1c2d3e4f5a6b")],
      lastCopiedAt: base.addingTimeInterval(90)
    ))
    let pipeline = EmbeddingPipeline(store: store, embedder: embedder)
    _ = try awaitSync { try await pipeline.drain() }

    let builder = GraphBuilder(store: store, k: 4, similarityFloor: 0.05)
    let (nodes, edges) = try builder.graph()
    #expect(nodes.contains(uuid))
    #expect(edges.contains { $0.source == uuid || $0.target == uuid })

    try builder.rebuild()
    #expect(try store.layout()[uuid] != nil)
    #expect(try store.unplacedClipIDs(limit: 10).isEmpty)
  }
}

/// Runs an async throwing closure to completion from a synchronous test.
private func awaitSync<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
  let semaphore = DispatchSemaphore(value: 0)
  nonisolated(unsafe) var result: Result<T, Error>!
  Task.detached {
    do { result = .success(try await body()) } catch { result = .failure(error) }
    semaphore.signal()
  }
  semaphore.wait()
  return try result.get()
}

@Suite("Display separation")
struct SeparationTests {
  @Test("coincident points are pulled apart, deterministically, without moving far")
  func separatesStacks() {
    var points = (0..<40).map { _ in LayoutPoint(x: 0, y: 0) }
    points += (0..<40).map { index in LayoutPoint(x: 20 + Double(index % 7), y: 20 + Double(index / 7)) }
    let once = LayoutSeparation.separate(points)
    let twice = LayoutSeparation.separate(points)
    #expect(once == twice)
    // The stack at the origin is no longer a single point...
    let stack = once.prefix(40)
    let distinct = Set(stack.map { "\(($0.x * 1000).rounded()),\(($0.y * 1000).rounded())" })
    #expect(distinct.count == 40)
    // ...and stays near where the layout put it.
    #expect(stack.allSatisfy { hypot($0.x, $0.y) < 5 })
  }
}

@Suite("Batch placement")
struct BatchPlacementTests {
  @Test("placing many clips at once matches the map's structure")
  func placesBatch() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let base = Date(timeIntervalSince1970: 10_000)
    let bodies = ["tls certificate expired", "certificate expired again in tls", "oat milk and bread", "bread and oat milk list"]
    for (offset, body) in bodies.enumerated() {
      try store.insert(NewClip(contents: [text(body)], lastCopiedAt: base.addingTimeInterval(Double(offset) * 4_000)))
    }
    _ = try awaitSync { try await EmbeddingPipeline(store: store, embedder: HashingEmbedder()).drain() }
    let builder = GraphBuilder(store: store, k: 3, similarityFloor: 0.05)
    try builder.rebuild()

    var fresh: [Int64] = []
    for body in ["tls certificate expired today", "oat milk, bread, eggs"] {
      fresh.append(try store.insert(NewClip(contents: [text(body)], lastCopiedAt: base.addingTimeInterval(50_000))))
    }
    _ = try awaitSync { try await EmbeddingPipeline(store: store, embedder: HashingEmbedder()).drain() }
    #expect(try builder.placeNewClips(fresh) == 2)
    let layout = try store.layout()
    #expect(fresh.allSatisfy { layout[$0] != nil })
    #expect(try store.unplacedClipIDs(limit: 10).isEmpty)
  }
}
