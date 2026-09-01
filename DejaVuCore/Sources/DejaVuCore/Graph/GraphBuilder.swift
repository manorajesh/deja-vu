import Foundation

public struct GraphBuildResult: Sendable, Equatable {
  public var nodes: Int = 0
  public var edges: Int = 0
  public var layoutVersion: Int = 0
  /// Mean distance every retained node moved. The number that says whether the map drifted
  /// or teleported.
  public var meanDrift: Double = 0
}

/// Builds the similarity graph and its layout from the archive.
public struct GraphBuilder: Sendable {
  public let store: ArchiveStore
  public var k: Int
  public var similarityFloor: Float
  public var parameters: LayoutParameters

  public init(
    store: ArchiveStore,
    k: Int = KNN.defaultK,
    similarityFloor: Float = KNN.defaultSimilarityFloor,
    parameters: LayoutParameters = .default
  ) {
    self.store = store
    self.k = k
    self.similarityFloor = similarityFloor
    self.parameters = parameters
  }

  /// A full relayout.
  ///
  /// Always seeded from the previous coordinates and Procrustes-aligned back onto them
  /// afterwards. Both halves are needed: seeding keeps the optimiser in the same basin, and
  /// the alignment removes the rotation and reflection freedom the objective does not
  /// constrain at all.
  @discardableResult
  public func rebuild() throws -> GraphBuildResult {
    let vectors = try store.allVectors(kind: .text)
    // A single clip still needs a position. Bailing out here left the very first clip in a
    // new archive absent from the map entirely, with nothing to explain why.
    guard !vectors.isEmpty else { return GraphBuildResult() }

    let matrix = VectorMatrix(vectors: vectors)
    let neighbours = KNN.neighbours(in: matrix, k: k, floor: similarityFloor)
    let edges = KNN.symmetrize(neighbours)

    let previous = try store.layout()
    let raw = LayoutOptimizer.layout(
      ids: matrix.ids,
      edges: edges,
      initial: previous,
      parameters: parameters
    )
    let aligned = Procrustes.align(raw, to: previous)

    let version = try store.currentLayoutVersion() + 1
    try store.saveLayout(aligned, version: version)

    var drift = 0.0
    var moved = 0
    for (id, point) in aligned {
      guard let old = previous[id] else { continue }
      drift += ((point.x - old.x) * (point.x - old.x) + (point.y - old.y) * (point.y - old.y)).squareRoot()
      moved += 1
    }

    return GraphBuildResult(
      nodes: matrix.count,
      edges: edges.count,
      layoutVersion: version,
      meanDrift: moved > 0 ? drift / Double(moved) : 0
    )
  }

  /// Places one newly-embedded clip against the existing map, leaving every other node
  /// exactly where it was.
  @discardableResult
  public func placeNewClip(_ clipID: Int64) throws -> LayoutPoint? {
    guard let vector = try store.vector(for: clipID, kind: .text) else { return nil }
    let existing = try store.layout()
    guard !existing.isEmpty else {
      let point = LayoutOptimizer.placeNewPoint(
        neighbours: [], existing: [:], seed: UInt64(bitPattern: clipID)
      )
      try store.setLayoutPoint(point, clipID: clipID, version: try store.currentLayoutVersion())
      return point
    }

    let matrix = VectorMatrix(vectors: try store.allVectors(kind: .text).filter { $0.clipID != clipID })
    let query = Quantizer.normalize(
      QuantizedVector(values: vector.int8, scale: vector.scale, offset: vector.offset).dequantized()
    )
    let neighbours = KNN.search(
      query: query,
      binaryCodes: try store.binaryCodes(kind: .text).filter { $0.clipID != clipID },
      matrix: matrix,
      limit: k
    ).filter { $0.similarity >= similarityFloor }

    let point = LayoutOptimizer.placeNewPoint(
      neighbours: neighbours,
      existing: existing,
      seed: UInt64(bitPattern: clipID)
    )
    try store.setLayoutPoint(point, clipID: clipID, version: try store.currentLayoutVersion())
    return point
  }

  /// Semantic search: embeds the query in the same space and ranks by cosine similarity.
  public func semanticSearch(
    queryVector: [Float],
    limit: Int = 50
  ) throws -> [Neighbour] {
    let matrix = VectorMatrix(vectors: try store.allVectors(kind: .text))
    return KNN.search(
      query: queryVector,
      binaryCodes: try store.binaryCodes(kind: .text),
      matrix: matrix,
      limit: limit
    )
  }
}

/// Edges from *when* clips were copied rather than what they say.
///
/// This exists to answer the question the whole graph rests on before a single embedding is
/// computed: is a spatial view of clipboard history useful at all? Session edges plus
/// source-app colouring plus the date slider are enough to find out. If that is not useful,
/// no embedding model makes it so, and the expensive phases were never worth building.
public enum SessionGraph {
  /// Two clips are in the same session if they were copied within this of each other.
  public static let defaultGap: TimeInterval = 180

  public static func edges(
    timeline: [(clipID: Int64, timestamp: Date, app: String?)],
    gap: TimeInterval = defaultGap,
    sameAppBonus: Float = 0.35
  ) -> [GraphEdge] {
    guard timeline.count > 1 else { return [] }
    var edges: [GraphEdge] = []
    edges.reserveCapacity(timeline.count)

    for index in 1..<timeline.count {
      let previous = timeline[index - 1]
      let current = timeline[index]
      let delta = current.timestamp.timeIntervalSince(previous.timestamp)
      guard delta <= gap else { continue }
      // Closer in time is a stronger edge; copies from the same app are more likely to
      // belong to one piece of work than two unrelated things a minute apart.
      var weight = Float(1.0 - delta / gap)
      if let lhs = previous.app, let rhs = current.app, lhs == rhs {
        weight += sameAppBonus
      }
      edges.append(GraphEdge(
        source: Swift.min(previous.clipID, current.clipID),
        target: Swift.max(previous.clipID, current.clipID),
        weight: Swift.min(weight, 1.0)
      ))
    }
    return edges
  }
}
