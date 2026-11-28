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
///
/// Three sources of edges, never mixed in one vector space:
///
/// - **Text** k-NN: the backbone. Plain text, and the recognised text of screenshots.
/// - **Visual** k-NN, down-weighted: images that genuinely look alike — two photos of the
///   same whiteboard — even when neither has any text.
/// - **Time** anchors, for clips with no vector at all: UUIDs, hashes, bare numbers, file
///   references. They are deliberately never embedded, but they were copied *while doing
///   something*, and the clips copied around them say what. Without these edges such clips
///   would simply be missing from the map.
///
/// Edges from different sources between the same pair keep the stronger weight.
public struct GraphBuilder: Sendable {
  public let store: ArchiveStore
  public var k: Int
  public var similarityFloor: Float
  public var visualFloor: Float
  /// How hard a visual edge pulls relative to a text edge of the same similarity.
  public var visualWeight: Float
  /// How hard a clip with no vector is pulled toward the clips copied around it.
  public var temporalWeight: Float
  /// Clips further apart in time than this are not each other's context.
  public var temporalGap: TimeInterval
  public var parameters: LayoutParameters

  public init(
    store: ArchiveStore,
    k: Int = KNN.defaultK,
    similarityFloor: Float = KNN.defaultSimilarityFloor,
    visualFloor: Float = 0.72,
    visualWeight: Float = 0.6,
    temporalWeight: Float = 0.5,
    temporalGap: TimeInterval = 30 * 60,
    parameters: LayoutParameters = .default
  ) {
    self.store = store
    self.k = k
    self.similarityFloor = similarityFloor
    self.visualFloor = visualFloor
    self.visualWeight = visualWeight
    self.temporalWeight = temporalWeight
    self.temporalGap = temporalGap
    self.parameters = parameters
  }

  /// The graph, without laying it out: every node that can be placed, and every edge.
  public func graph() throws -> (ids: [Int64], edges: [GraphEdge]) {
    var weights: [EdgeKey: Float] = [:]
    func add(_ edges: [GraphEdge], scale: Float) {
      for edge in edges {
        let key = EdgeKey(edge.source, edge.target)
        weights[key] = Swift.max(weights[key] ?? 0, edge.weight * scale)
      }
    }

    let text = VectorMatrix(vectors: try store.allVectors(kind: .text))
    add(KNN.symmetrize(KNN.neighbours(in: text, k: k, floor: similarityFloor)), scale: 1)

    let visual = VectorMatrix(vectors: try store.allVectors(kind: .visual))
    add(KNN.symmetrize(KNN.neighbours(in: visual, k: Swift.max(k / 2, 2), floor: visualFloor)), scale: visualWeight)

    var nodes = Set(text.ids).union(visual.ids)
    let anchors = try temporalAnchors(vectored: nodes)
    add(anchors, scale: 1)
    for edge in anchors {
      nodes.insert(edge.source)
      nodes.insert(edge.target)
    }

    let edges = weights
      .map { GraphEdge(source: $0.key.low, target: $0.key.high, weight: $0.value) }
      .sorted { ($0.source, $0.target) < ($1.source, $1.target) }
    return (nodes.sorted(), edges)
  }

  /// Ties every clip without a vector to the vectored clips copied just before and after
  /// it. When nothing vectored is close in time, it is still tied — weakly — to the
  /// nearest one, so it lands in its own era of the map instead of at random.
  func temporalAnchors(vectored: Set<Int64>) throws -> [GraphEdge] {
    let timeline = try store.timeline()
    guard !vectored.isEmpty, timeline.count > vectored.count else { return [] }

    // For each position, the nearest vectored entry at or before it and at or after it.
    var previous = [Int?](repeating: nil, count: timeline.count)
    var next = [Int?](repeating: nil, count: timeline.count)
    var last: Int?
    for index in timeline.indices {
      if vectored.contains(timeline[index].clipID) { last = index }
      previous[index] = last
    }
    last = nil
    for index in timeline.indices.reversed() {
      if vectored.contains(timeline[index].clipID) { last = index }
      next[index] = last
    }

    var edges: [GraphEdge] = []
    for index in timeline.indices where !vectored.contains(timeline[index].clipID) {
      let clip = timeline[index]
      var candidates: [(index: Int, delta: TimeInterval)] = []
      for neighbour in [previous[index], next[index]].compactMap({ $0 }) {
        candidates.append((neighbour, abs(timeline[neighbour].timestamp.timeIntervalSince(clip.timestamp))))
      }
      guard !candidates.isEmpty else { continue }

      let close = candidates.filter { $0.delta <= temporalGap }
      let chosen = close.isEmpty ? [candidates.min { $0.delta < $1.delta }!] : close
      for candidate in chosen {
        let other = timeline[candidate.index]
        var weight: Float
        if candidate.delta <= temporalGap {
          weight = temporalWeight * Float(1 - candidate.delta / temporalGap) + 0.15
          if let lhs = clip.app, lhs == other.app { weight += 0.15 }
        } else {
          weight = 0.08
        }
        edges.append(GraphEdge(
          source: Swift.min(clip.clipID, other.clipID),
          target: Swift.max(clip.clipID, other.clipID),
          weight: Swift.min(weight, 1)
        ))
      }
    }
    return edges
  }

  /// A full relayout.
  ///
  /// Always seeded from the previous coordinates and Procrustes-aligned back onto them
  /// afterwards. Both halves are needed: seeding keeps the optimiser in the same basin, and
  /// the alignment removes the rotation and reflection freedom the objective does not
  /// constrain at all.
  @discardableResult
  public func rebuild() throws -> GraphBuildResult {
    let (ids, edges) = try graph()
    // A single clip still needs a position. Bailing out here left the very first clip in a
    // new archive absent from the map entirely, with nothing to explain why.
    guard !ids.isEmpty else { return GraphBuildResult() }

    let previous = try store.layout()
    let raw = LayoutOptimizer.layout(
      ids: ids,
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
      nodes: ids.count,
      edges: edges.count,
      layoutVersion: version,
      meanDrift: moved > 0 ? drift / Double(moved) : 0
    )
  }

  /// Places one clip against the existing map, leaving every other node exactly where it
  /// was. Text neighbours first; an image with no text is placed by what it looks like; a
  /// clip with neither is placed by when it was copied.
  @discardableResult
  public func placeNewClip(_ clipID: Int64) throws -> LayoutPoint? {
    let existing = try store.layout()
    var neighbours: [Neighbour] = []

    if let vector = try store.vector(for: clipID, kind: .text) {
      neighbours = try nearest(to: vector, kind: .text, floor: similarityFloor, excluding: clipID)
    } else if let vector = try store.vector(for: clipID, kind: .visual) {
      neighbours = try nearest(to: vector, kind: .visual, floor: visualFloor, excluding: clipID)
    } else {
      let vectored = try store.vectoredClipIDs()
      guard !vectored.isEmpty else { return nil }
      neighbours = try temporalAnchors(vectored: vectored)
        .filter { $0.source == clipID || $0.target == clipID }
        .map { Neighbour(id: $0.source == clipID ? $0.target : $0.source, similarity: $0.weight) }
      if neighbours.isEmpty { return nil }
    }

    let point = LayoutOptimizer.placeNewPoint(
      neighbours: neighbours,
      existing: existing,
      seed: UInt64(bitPattern: clipID)
    )
    try store.setLayoutPoint(point, clipID: clipID, version: try store.currentLayoutVersion())
    return point
  }

  /// Places many clips at once against the existing map. The same rules as
  /// `placeNewClip`, but every vector is read and dequantised once for the whole batch
  /// rather than once per clip, which is the difference between milliseconds and minutes
  /// after an import.
  @discardableResult
  public func placeNewClips(_ clipIDs: [Int64]) throws -> Int {
    guard !clipIDs.isEmpty else { return 0 }
    var existing = try store.layout()
    let pending = Set(clipIDs)
    let textVectors = try store.allVectors(kind: .text)
    let visualVectors = try store.allVectors(kind: .visual)
    let textByID = Dictionary(textVectors.map { ($0.clipID, $0) }, uniquingKeysWith: { lhs, _ in lhs })
    let visualByID = Dictionary(visualVectors.map { ($0.clipID, $0) }, uniquingKeysWith: { lhs, _ in lhs })
    // Anchor only to clips already on the map: placing against a clip that is itself
    // still waiting would chain guesses together.
    let textMatrix = VectorMatrix(vectors: textVectors.filter { existing[$0.clipID] != nil })
    let visualMatrix = VectorMatrix(vectors: visualVectors.filter { existing[$0.clipID] != nil })
    let textCodes = textVectors.filter { existing[$0.clipID] != nil }.map { (clipID: $0.clipID, code: $0.binary) }
    let visualCodes = visualVectors.filter { existing[$0.clipID] != nil }.map { (clipID: $0.clipID, code: $0.binary) }
    let vectored = Set(textByID.keys).union(visualByID.keys)
    let anchors = try temporalAnchors(vectored: vectored).filter { pending.contains($0.source) || pending.contains($0.target) }
    let version = try store.currentLayoutVersion()

    var placed: [Int64: LayoutPoint] = [:]
    for clipID in clipIDs {
      var neighbours: [Neighbour] = []
      if let vector = textByID[clipID], textMatrix.count > 0 {
        neighbours = KNN.search(query: Self.restored(vector), binaryCodes: textCodes, matrix: textMatrix, limit: k)
          .filter { $0.id != clipID && $0.similarity >= similarityFloor }
      } else if let vector = visualByID[clipID], visualMatrix.count > 0 {
        neighbours = KNN.search(query: Self.restored(vector), binaryCodes: visualCodes, matrix: visualMatrix, limit: k)
          .filter { $0.id != clipID && $0.similarity >= visualFloor }
      } else if textByID[clipID] == nil, visualByID[clipID] == nil {
        neighbours = anchors
          .filter { $0.source == clipID || $0.target == clipID }
          .map { Neighbour(id: $0.source == clipID ? $0.target : $0.source, similarity: $0.weight) }
        if neighbours.isEmpty { continue }
      }
      let point = LayoutOptimizer.placeNewPoint(neighbours: neighbours, existing: existing, seed: UInt64(bitPattern: clipID))
      placed[clipID] = point
      existing[clipID] = point
    }
    try store.saveLayout(placed, version: version)
    return placed.count
  }

  private static func restored(_ vector: ClipVector) -> [Float] {
    Quantizer.normalize(QuantizedVector(values: vector.int8, scale: vector.scale, offset: vector.offset).dequantized())
  }

  private func nearest(to vector: ClipVector, kind: VectorKind, floor: Float, excluding clipID: Int64) throws -> [Neighbour] {
    let matrix = VectorMatrix(vectors: try store.allVectors(kind: kind).filter { $0.clipID != clipID })
    guard matrix.count > 0 else { return [] }
    let query = Quantizer.normalize(
      QuantizedVector(values: vector.int8, scale: vector.scale, offset: vector.offset).dequantized()
    )
    return KNN.search(
      query: query,
      binaryCodes: try store.binaryCodes(kind: kind).filter { $0.clipID != clipID },
      matrix: matrix,
      limit: k
    ).filter { $0.similarity >= floor }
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

  private struct EdgeKey: Hashable {
    let low: Int64
    let high: Int64
    init(_ lhs: Int64, _ rhs: Int64) {
      low = Swift.min(lhs, rhs)
      high = Swift.max(lhs, rhs)
    }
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
