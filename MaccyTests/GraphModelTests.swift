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
    model.load()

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
    model.load()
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

  func testSelectionLoadsContentOnDemand() async throws {
    let id = try insert("a very specific sentence about invoices and postage")
    try await buildGraph()

    let model = GraphModel(store: store, embedder: HashingEmbedder())
    model.load()
    XCTAssertNil(model.selected)

    model.selectedID = id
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
    model.load()
    XCTAssertEqual(model.nodes.count, 3)

    // Restrict to the tail of the span.
    model.rangeStart = 0.9
    model.load()
    XCTAssertEqual(model.nodes.count, 1)
    XCTAssertTrue(model.nodes[0].title.contains("grocery"))
  }

  func testSourceAppColourIsStableAndDistinct() {
    XCTAssertEqual(GraphModel.hue(for: "com.apple.Safari"), GraphModel.hue(for: "com.apple.Safari"))
    XCTAssertNotEqual(GraphModel.hue(for: "com.apple.Safari"), GraphModel.hue(for: "com.apple.dt.Xcode"))
  }
}
