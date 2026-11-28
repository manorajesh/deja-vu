import XCTest
import DejaVuCore
@testable import DejaVu

/// Covers the graph window's data layer without needing a window.
///
/// The drawing is hard to assert on; what matters here is that the model reads positions
/// from the archive, that search highlights rather than filters, and that a structured token
/// never drags the whole map into one cluster.
@MainActor
class GraphModelTests: XCTestCase {
  private var directory: URL!
  private var store: ArchiveStore!

  override func setUpWithError() throws {
    directory = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("dejavu-graph-tests-\(UUID().uuidString)")
    store = try ArchiveStore(directory: directory, keyStore: InMemoryKeyStore())
  }

  override func tearDown() {
    store = nil
    try? FileManager.default.removeItem(at: directory)
    super.tearDown()
  }

  @discardableResult
  private func insert(_ text: String, at date: Date = Date(), app: String? = nil) throws -> Int64 {
    try store.insert(NewClip(
      contents: [ClipContent(pasteboardType: PasteboardType.string, value: Data(text.utf8))],
      sourceAppBundleID: app,
      title: text,
      firstCopiedAt: date,
      lastCopiedAt: date
    ))
  }

  private func buildGraph() async throws {
    _ = try await EmbeddingPipeline(store: store, embedder: HashingEmbedder()).drain()
    _ = try GraphBuilder(store: store, k: 4, similarityFloor: 0.15).rebuild()
  }

  func testLoadsPositionedClips() async throws {
    for text in [
      "the tls certificate expired during deployment",
      "deployment failed because the certificate expired",
      "buy oat milk and coffee beans on the way home",
      "shopping list: coffee beans, oat milk, bread"
    ] {
      try insert(text)
    }
    try await buildGraph()

    let model = GraphModel(store: store, embedder: HashingEmbedder())
    await model.reload()

    XCTAssertEqual(model.nodes.count, 4)
    XCTAssertTrue(model.nodes.allSatisfy { $0.position.x.isFinite && $0.position.y.isFinite })
    XCTAssertTrue(model.worldBounds.width > 0)
    XCTAssertTrue(model.status.contains("4"))
  }

  func testSearchHighlightsWithoutFiltering() async throws {
    try insert("the tls certificate expired during deployment")
    try insert("deployment failed because the certificate expired")
    try insert("buy oat milk and coffee beans on the way home")
    try await buildGraph()

    let model = GraphModel(store: store, embedder: HashingEmbedder())
    await model.reload()
    let nodeCount = model.nodes.count

    model.searchQuery = "certificate"
    // The search is debounced, so give it room to land.
    try await Task.sleep(for: .milliseconds(600))

    XCTAssertFalse(model.matchedIDs.isEmpty, "expected matches")
    // Every node stays on the map — matches are highlighted, never filtered.
    XCTAssertEqual(model.nodes.count, nodeCount)
    XCTAssertLessThan(model.matchedIDs.count, nodeCount, "the grocery clip should not match")
    // And the query itself gets a position.
    XCTAssertNotNil(model.queryPosition)
  }

  func testTimeModeSpiralsNewestToTheCentre() async throws {
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    for index in 0..<12 {
      // Twelve sessions, a day apart.
      try insert("note number \(index) about something", at: base.addingTimeInterval(Double(index) * 86_400))
    }
    try await buildGraph()
    let model = GraphModel(store: store, embedder: HashingEmbedder())
    await model.reload()
    let positions = GraphModel.spiralLayout(of: model.nodes)
    XCTAssertEqual(positions.count, model.nodes.count)
    let newest = try XCTUnwrap(model.nodes.max { $0.timestamp < $1.timestamp })
    let oldest = try XCTUnwrap(model.nodes.min { $0.timestamp < $1.timestamp })
    let distance = { (point: CGPoint) in hypot(point.x, point.y) }
    XCTAssertLessThan(distance(positions[newest.id]!), distance(positions[oldest.id]!))
  }

  func testZoomKeepsThePointUnderTheCursorFixed() async throws {
    try insert("one clip")
    try insert("another clip entirely")
    try await buildGraph()
    let model = GraphModel(store: store, embedder: HashingEmbedder())
    model.viewSize = CGSize(width: 800, height: 600)
    await model.reload()
    let cursor = CGPoint(x: 210, y: 140)
    let before = model.toWorld(cursor)
    model.zoom(by: 2.5, at: cursor)
    let after = model.toWorld(cursor)
    XCTAssertEqual(before.x, after.x, accuracy: 1e-9)
    XCTAssertEqual(before.y, after.y, accuracy: 1e-9)
  }

  func testSelectionLoadsContentOnDemand() async throws {
    let id = try insert("a very specific sentence about invoices and postage")
    try await buildGraph()

    let model = GraphModel(store: store, embedder: HashingEmbedder())
    await model.reload()
    XCTAssertNil(model.selected)

    model.selectedID = id
    await model.selectionLoaded()
    let selected = try XCTUnwrap(model.selected)
    XCTAssertEqual(selected.id, id)
    XCTAssertEqual(selected.text, "a very specific sentence about invoices and postage")
  }

  func testDateRangeNarrowsWhatIsShown() async throws {
    let old = Date(timeIntervalSince1970: 1_600_000_000)
    let recent = Date(timeIntervalSince1970: 1_700_000_000)
    try insert("an old note about certificates and deployments", at: old)
    try insert("another old note about deployments and certificates", at: old.addingTimeInterval(60))
    try insert("a recent note about grocery shopping and coffee", at: recent)
    try await buildGraph()

    let model = GraphModel(store: store, embedder: HashingEmbedder())
    await model.reload()
    XCTAssertEqual(model.nodes.count, 3)

    // Restrict to the tail of the span.
    model.rangeStart = 0.9
    await model.reload()
    XCTAssertEqual(model.nodes.count, 1)
    XCTAssertTrue(model.nodes[0].title.contains("grocery"))
  }

  func testLinksJoinRelatedClips() async throws {
    let certificate = try insert("the tls certificate expired during deployment")
    let deployment = try insert("deployment failed because the tls certificate expired")
    try insert("buy oat milk and coffee beans on the way home")
    try await buildGraph()

    let model = GraphModel(store: store, embedder: HashingEmbedder())
    await model.reload()
    await model.linksLoaded()

    let ids = model.links.map { (model.nodes[$0.0].id, model.nodes[$0.1].id) }
    XCTAssertTrue(ids.contains { Set([$0.0, $0.1]) == Set([certificate, deployment]) })
    XCTAssertEqual(model.adjacency.count, model.nodes.count)
  }
}
