import Foundation
import Testing
@testable import DejaVuCore

private func text(_ string: String) -> ClipContent {
  ClipContent(pasteboardType: PasteboardType.string, value: Data(string.utf8))
}

/// Three well-separated clusters in vector space, so tests can assert that structure
/// actually survives kNN and layout.
private func clusteredVectors(perCluster: Int = 8, dimensions: Int = 32) -> [ClipVector] {
  var vectors: [ClipVector] = []
  var id: Int64 = 1
  for cluster in 0..<3 {
    for member in 0..<perCluster {
      var raw = [Float](repeating: 0, count: dimensions)
      // Each cluster occupies its own third of the dimensions.
      for index in 0..<dimensions where index / (dimensions / 3) == cluster {
        raw[index] = 1.0 + Float(member) * 0.01
      }
      raw[(cluster * 7 + member) % dimensions] += 0.05
      let normalized = Quantizer.normalize(raw)
      let quantized = Quantizer.quantize(normalized)
      vectors.append(ClipVector(
        clipID: id, kind: .text, modelVersion: "test", prefixVersion: "v1",
        dims: dimensions, int8: quantized.values, scale: quantized.scale,
        offset: quantized.offset, binary: Quantizer.binarize(normalized)
      ))
      id += 1
    }
  }
  return vectors
}

@Suite("kNN")
struct KNNTests {
  @Test("neighbours come from the same cluster")
  func neighboursRespectClusters() {
    let vectors = clusteredVectors()
    let matrix = VectorMatrix(vectors: vectors)
    #expect(matrix.count == 24)

    let neighbours = KNN.neighbours(in: matrix, k: 5, floor: 0.5)
    // Clip 1 is in cluster 0, whose members are ids 1...8.
    let first = try! #require(neighbours[1])
    #expect(!first.isEmpty)
    #expect(first.allSatisfy { $0.id >= 1 && $0.id <= 8 })
    // Sorted best-first.
    #expect(first == first.sorted { $0.similarity > $1.similarity })
  }

  @Test("the similarity floor keeps unrelated clips disconnected")
  func floorDisconnectsUnrelated() {
    let matrix = VectorMatrix(vectors: clusteredVectors())
    let permissive = KNN.symmetrize(KNN.neighbours(in: matrix, k: 20, floor: -1))
    let strict = KNN.symmetrize(KNN.neighbours(in: matrix, k: 20, floor: 0.5))
    #expect(strict.count < permissive.count)
    // With a floor, no edge crosses between clusters (ids 1-8, 9-16, 17-24).
    for edge in strict {
      #expect((edge.source - 1) / 8 == (edge.target - 1) / 8)
    }
  }

  @Test("symmetrising produces undirected edges with no duplicates")
  func symmetrization() {
    let neighbours: [Int64: [Neighbour]] = [
      1: [Neighbour(id: 2, similarity: 0.9)],
      2: [Neighbour(id: 1, similarity: 0.8), Neighbour(id: 3, similarity: 0.7)],
      3: []
    ]
    let edges = KNN.symmetrize(neighbours)
    #expect(edges.count == 2)
    // Canonical orientation: every edge is stored low-id first, so (1,2) and (2,1) cannot
    // both appear.
    #expect(edges.allSatisfy { $0.source < $0.target })
    // The stronger of the two directed weights wins.
    #expect(edges.first { $0.source == 1 && $0.target == 2 }?.weight == 0.9)
  }

  @Test("blocking does not change the answer")
  func blockingIsTransparent() {
    let matrix = VectorMatrix(vectors: clusteredVectors(perCluster: 12))
    let wholeInOne = KNN.neighbours(in: matrix, k: 6, floor: 0.3, blockRows: 1_000)
    let banded = KNN.neighbours(in: matrix, k: 6, floor: 0.3, blockRows: 5)
    #expect(wholeInOne.count == banded.count)
    for (id, expected) in wholeInOne {
      #expect(banded[id]?.map(\.id) == expected.map(\.id), "row \(id)")
    }
  }

  @Test("two-stage search ranks the true nearest neighbour first")
  func twoStageSearch() {
    let vectors = clusteredVectors()
    let matrix = VectorMatrix(vectors: vectors)
    let codes = vectors.map { (clipID: $0.clipID, code: $0.binary) }
    // Query with cluster 2's own first member.
    let target = vectors[16]
    let query = QuantizedVector(values: target.int8, scale: target.scale, offset: target.offset).dequantized()

    let hits = KNN.search(query: query, binaryCodes: codes, matrix: matrix, limit: 5)
    #expect(hits.first?.id == target.clipID)
    #expect(hits.allSatisfy { $0.id >= 17 && $0.id <= 24 })
  }
}

@Suite("Layout")
struct LayoutTests {
  private func clusteredGraph() -> (ids: [Int64], edges: [GraphEdge]) {
    let matrix = VectorMatrix(vectors: clusteredVectors())
    return (matrix.ids, KNN.symmetrize(KNN.neighbours(in: matrix, k: 5, floor: 0.5)))
  }

  @Test("the same input always produces the same map")
  func deterministic() {
    let graph = clusteredGraph()
    let first = LayoutOptimizer.layout(ids: graph.ids, edges: graph.edges)
    let second = LayoutOptimizer.layout(ids: graph.ids, edges: graph.edges)
    #expect(first == second)
  }

  @Test("connected clips end up closer than unconnected ones")
  func clustersSeparateInThePlane() {
    let graph = clusteredGraph()
    let points = LayoutOptimizer.layout(ids: graph.ids, edges: graph.edges)
    #expect(points.count == 24)

    func distance(_ lhs: Int64, _ rhs: Int64) -> Double {
      let a = points[lhs]!, b = points[rhs]!
      return ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }
    // Mean within-cluster distance must be clearly below mean across-cluster distance.
    var within: [Double] = []
    var across: [Double] = []
    for lhs in graph.ids {
      for rhs in graph.ids where lhs < rhs {
        ((lhs - 1) / 8 == (rhs - 1) / 8 ? { within.append($0) } : { across.append($0) })(distance(lhs, rhs))
      }
    }
    let meanWithin = within.reduce(0, +) / Double(within.count)
    let meanAcross = across.reduce(0, +) / Double(across.count)
    #expect(meanWithin < meanAcross)
  }

  @Test("a new clip lands among its neighbours without moving anything else")
  func newPointGoesNearNeighbours() {
    let existing: [Int64: LayoutPoint] = [
      1: LayoutPoint(x: 10, y: 10),
      2: LayoutPoint(x: 11, y: 9),
      3: LayoutPoint(x: -20, y: -20)
    ]
    let point = LayoutOptimizer.placeNewPoint(
      neighbours: [Neighbour(id: 1, similarity: 0.9), Neighbour(id: 2, similarity: 0.8)],
      existing: existing,
      seed: 42
    )
    #expect(abs(point.x - 10.5) < 1.5)
    #expect(abs(point.y - 9.5) < 1.5)
  }

  @Test("identical clips are jittered apart so they stay individually clickable")
  func jitterSeparatesIdenticalClips() {
    let existing: [Int64: LayoutPoint] = [1: LayoutPoint(x: 5, y: 5)]
    let neighbours = [Neighbour(id: 1, similarity: 1.0)]
    let a = LayoutOptimizer.placeNewPoint(neighbours: neighbours, existing: existing, seed: 1)
    let b = LayoutOptimizer.placeNewPoint(neighbours: neighbours, existing: existing, seed: 2)
    #expect(a != b)
    #expect(abs(a.x - 5) < 0.4 && abs(b.x - 5) < 0.4)
  }
}

@Suite("Procrustes")
struct ProcrustesTests {
  @Test("recovers a rotation, scale and translation exactly")
  func recoversKnownTransform() {
    let original: [Int64: LayoutPoint] = [
      1: LayoutPoint(x: 1, y: 0), 2: LayoutPoint(x: 0, y: 2),
      3: LayoutPoint(x: -3, y: 1), 4: LayoutPoint(x: 2, y: -2)
    ]
    let applied = Procrustes.Transform(rotation: .pi / 3, scale: 1.7, translationX: 4, translationY: -6)
    let moved = original.mapValues(applied.apply(to:))

    let aligned = Procrustes.align(moved, to: original)
    for (id, point) in aligned {
      #expect(abs(point.x - original[id]!.x) < 1e-6, "x for \(id)")
      #expect(abs(point.y - original[id]!.y) < 1e-6, "y for \(id)")
    }
  }

  @Test("does nothing when there is no previous map to align to")
  func identityWithoutPrevious() {
    let layout: [Int64: LayoutPoint] = [1: LayoutPoint(x: 3, y: 4)]
    #expect(Procrustes.align(layout, to: [:]) == layout)
    #expect(Procrustes.fit(source: layout, target: layout) == .identity) // too few shared points
  }

  @Test("a relayout drifts rather than teleports")
  func relayoutIsStable() {
    let matrix = VectorMatrix(vectors: clusteredVectors())
    let edges = KNN.symmetrize(KNN.neighbours(in: matrix, k: 5, floor: 0.5))

    let first = LayoutOptimizer.layout(ids: matrix.ids, edges: edges)
    // A second run from a different seed: without seeding and alignment this can come out
    // rotated or mirrored, which is exactly what would destroy the user's spatial memory.
    var shuffled = LayoutParameters.default
    shuffled.seed = 0xdead_beef_cafe_0001
    let unseeded = LayoutOptimizer.layout(ids: matrix.ids, edges: edges, parameters: shuffled)
    let seeded = LayoutOptimizer.layout(ids: matrix.ids, edges: edges, initial: first, parameters: shuffled)

    func meanDrift(_ layout: [Int64: LayoutPoint]) -> Double {
      let aligned = Procrustes.align(layout, to: first)
      let drifts = aligned.map { id, point -> Double in
        let old = first[id]!
        return ((point.x - old.x) * (point.x - old.x) + (point.y - old.y) * (point.y - old.y)).squareRoot()
      }
      return drifts.reduce(0, +) / Double(drifts.count)
    }

    #expect(meanDrift(seeded) < meanDrift(unseeded))
  }
}

@Suite("Graph builder")
struct GraphBuilderTests {
  private func populatedStore(_ dir: TempDirectory) throws -> ArchiveStore {
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let phrases = [
      "the tls certificate expired during deployment",
      "deployment halted: tls certificate has expired",
      "certificate renewal for the deployment pipeline",
      "grocery list oat milk bread and coffee beans",
      "buy coffee beans and oat milk on the way home",
      "shopping: bread coffee beans oat milk",
      "the quarterly revenue forecast spreadsheet",
      "revenue forecast for the next quarter",
      "quarterly forecast of revenue and costs"
    ]
    for phrase in phrases {
      _ = try store.insert(NewClip(contents: [text(phrase)], title: phrase))
    }
    return store
  }

  @Test("a full build produces nodes, edges and a saved layout")
  func buildsAndPersists() async throws {
    let dir = TempDirectory()
    let store = try populatedStore(dir)
    _ = try await EmbeddingPipeline(store: store, embedder: HashingEmbedder()).drain()

    let builder = GraphBuilder(store: store, k: 4, similarityFloor: 0.15)
    let result = try builder.rebuild()
    #expect(result.nodes == 9)
    #expect(result.edges > 0)
    #expect(result.layoutVersion == 1)

    let layout = try store.layout()
    #expect(layout.count == 9)
    // The projection view exposes positions without ever touching content.
    let projections = try store.projections()
    #expect(projections.count == 9)
    #expect(projections.allSatisfy { $0.x.isFinite && $0.y.isFinite })
  }

  @Test("rebuilding keeps the map in place")
  func rebuildIsStable() async throws {
    let dir = TempDirectory()
    let store = try populatedStore(dir)
    _ = try await EmbeddingPipeline(store: store, embedder: HashingEmbedder()).drain()
    let builder = GraphBuilder(store: store, k: 4, similarityFloor: 0.15)

    _ = try builder.rebuild()
    let before = try store.layout()
    let second = try builder.rebuild()
    let after = try store.layout()

    #expect(second.layoutVersion == 2)
    // Every node still recognisably where it was, relative to the map's own scale.
    let spread = before.values.map(\.x).max()! - before.values.map(\.x).min()!
    #expect(second.meanDrift < spread * 0.25)
    #expect(after.count == before.count)
  }

  @Test("a new clip is placed near its neighbours and nothing else moves")
  func placingOneClipLeavesTheRestAlone() async throws {
    let dir = TempDirectory()
    let store = try populatedStore(dir)
    let pipeline = EmbeddingPipeline(store: store, embedder: HashingEmbedder())
    _ = try await pipeline.drain()
    let builder = GraphBuilder(store: store, k: 4, similarityFloor: 0.15)
    _ = try builder.rebuild()
    let before = try store.layout()

    let newClip = try store.insert(NewClip(
      contents: [text("tls certificate expired again during the deployment")],
      title: "tls certificate expired again"
    ))
    _ = try await pipeline.drain()
    let placed = try #require(try builder.placeNewClip(newClip))
    #expect(placed.x.isFinite && placed.y.isFinite)

    let after = try store.layout()
    #expect(after.count == before.count + 1)
    // Existing nodes are untouched — a copy must never rearrange the map under the user.
    for (id, point) in before {
      #expect(after[id] == point, "clip \(id) moved")
    }
  }

  @Test("a lone clip still gets a position")
  func singleClipIsPlaced() async throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    _ = try store.insert(NewClip(contents: [text("the only thing in this archive so far")]))
    _ = try await EmbeddingPipeline(store: store, embedder: HashingEmbedder()).drain()

    let result = try GraphBuilder(store: store).rebuild()
    #expect(result.nodes == 1)
    #expect(try store.layout().count == 1)
    // And it reaches the graph's projection read, which is what the window draws.
    #expect(try store.projections().count == 1)
  }

  @Test("session edges connect clips copied close together in time")
  func sessionEdges() throws {
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let timeline: [(clipID: Int64, timestamp: Date, app: String?)] = [
      (1, base, "com.apple.Safari"),
      (2, base.addingTimeInterval(10), "com.apple.Safari"),
      (3, base.addingTimeInterval(30), "com.apple.dt.Xcode"),
      (4, base.addingTimeInterval(4_000), "com.apple.dt.Xcode")
    ]
    let edges = SessionGraph.edges(timeline: timeline)
    // 1-2 and 2-3 are within the gap; 3-4 is four thousand seconds later and is not.
    #expect(edges.map { [$0.source, $0.target] } == [[1, 2], [2, 3]])
    // Same app and closer in time, so 1-2 binds harder than 2-3.
    #expect(edges[0].weight > edges[1].weight)
  }
}
