import Foundation

public struct LayoutPoint: Sendable, Equatable {
  public var x: Double
  public var y: Double

  public init(x: Double, y: Double) {
    self.x = x
    self.y = y
  }
}

/// A small, seedable PRNG.
///
/// Determinism is not a nicety here. The layout is the user's spatial memory of their own
/// history; if the same inputs produced a different map each run, the premise fails. So
/// every random choice — initial positions, jitter, negative sampling — comes from a seed
/// that is recorded and reused.
struct SplitMix64: RandomNumberGenerator {
  private var state: UInt64

  init(seed: UInt64) { state = seed }

  mutating func next() -> UInt64 {
    state = state &+ 0x9e37_79b9_7f4a_7c15
    var z = state
    z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
    z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
    return z ^ (z >> 31)
  }

  mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
    let unit = Double(next() >> 11) * (1.0 / 9_007_199_254_740_992.0)
    return range.lowerBound + unit * (range.upperBound - range.lowerBound)
  }
}

public struct LayoutParameters: Sendable {
  public var epochs: Int
  public var initialLearningRate: Double
  public var negativeSamples: Int
  /// The `a` and `b` of UMAP's smooth curve fit, for `min_dist = 0.1`, `spread = 1.0`.
  /// They shape how hard the attraction falls off with distance.
  public var a: Double
  public var b: Double
  public var seed: UInt64
  /// Guards against a single edge yanking a point across the map in one step.
  public var gradientClamp: Double
  /// Learning rate multiplier when the layout is seeded from existing coordinates.
  ///
  /// A relayout of an already-converged map should refine it, not re-anneal it. Starting
  /// again at the full rate re-shakes every node hard enough that the map visibly moves
  /// between runs even when nothing about the data changed — which is precisely the
  /// failure the seeding and the Procrustes alignment exist to prevent.
  public var refinementScale: Double

  public static let `default` = LayoutParameters(
    epochs: 300,
    initialLearningRate: 1.0,
    negativeSamples: 5,
    a: 1.577,
    b: 0.895,
    seed: 0x5eed_1234_5678_9abc,
    gradientClamp: 4.0,
    refinementScale: 0.25
  )

  public init(
    epochs: Int,
    initialLearningRate: Double,
    negativeSamples: Int,
    a: Double,
    b: Double,
    seed: UInt64,
    gradientClamp: Double,
    refinementScale: Double = 0.25
  ) {
    self.epochs = epochs
    self.initialLearningRate = initialLearningRate
    self.negativeSamples = negativeSamples
    self.a = a
    self.b = b
    self.seed = seed
    self.gradientClamp = gradientClamp
    self.refinementScale = refinementScale
  }
}

/// A hand-rolled UMAP-style force layout.
///
/// Attractive forces along k-NN edges, repulsive forces from uniformly sampled negatives,
/// learning rate decaying to zero. That is the whole algorithm; it is about two hundred
/// lines and needs no dependency, which for a component this central is worth more than the
/// last few percent of embedding quality a full UMAP implementation would buy.
public enum LayoutOptimizer {
  public static func layout(
    ids: [Int64],
    edges: [GraphEdge],
    initial: [Int64: LayoutPoint] = [:],
    parameters: LayoutParameters = .default
  ) -> [Int64: LayoutPoint] {
    guard !ids.isEmpty else { return [:] }
    guard ids.count > 1 else { return [ids[0]: initial[ids[0]] ?? LayoutPoint(x: 0, y: 0)] }

    var indexByID: [Int64: Int] = [:]
    indexByID.reserveCapacity(ids.count)
    for (index, id) in ids.enumerated() { indexByID[id] = index }

    var random = SplitMix64(seed: parameters.seed)
    var positions = [Double](repeating: 0, count: ids.count * 2)
    for (index, id) in ids.enumerated() {
      if let seeded = initial[id] {
        // Carrying previous coordinates forward is what makes a relayout a drift rather
        // than a teleport.
        positions[index * 2] = seeded.x
        positions[index * 2 + 1] = seeded.y
      } else {
        positions[index * 2] = random.nextDouble(in: -10...10)
        positions[index * 2 + 1] = random.nextDouble(in: -10...10)
      }
    }

    // Edges referencing ids outside this set (deleted between build and layout) are dropped.
    let resolved: [(Int, Int, Double)] = edges.compactMap { edge in
      guard let source = indexByID[edge.source], let target = indexByID[edge.target] else { return nil }
      return (source, target, Double(edge.weight))
    }
    guard !resolved.isEmpty else { return positionsAsPoints(positions, ids: ids) }

    let a = parameters.a
    let b = parameters.b
    let clamp = parameters.gradientClamp

    // Interpolate between annealing and refining by how much of the map was already placed.
    // A first run (nothing seeded) needs the full rate to find a structure at all; a
    // rebuild of a fully-seeded map only needs to settle.
    let seededFraction = ids.isEmpty ? 0 : Double(ids.filter { initial[$0] != nil }.count) / Double(ids.count)
    let learningRate = parameters.initialLearningRate
      * (1.0 - seededFraction * (1.0 - parameters.refinementScale))

    for epoch in 0..<parameters.epochs {
      let alpha = learningRate * (1.0 - Double(epoch) / Double(parameters.epochs))
      guard alpha > 0 else { break }

      for (source, target, weight) in resolved {
        // Attraction. Weight scales the pull so a strong similarity binds harder.
        var dx = positions[source * 2] - positions[target * 2]
        var dy = positions[source * 2 + 1] - positions[target * 2 + 1]
        var squared = dx * dx + dy * dy

        if squared > 0 {
          let coefficient = (-2.0 * a * b * pow(squared, b - 1.0)) / (a * pow(squared, b) + 1.0)
          let gradX = clampValue(coefficient * dx, clamp) * alpha * weight
          let gradY = clampValue(coefficient * dy, clamp) * alpha * weight
          positions[source * 2] += gradX
          positions[source * 2 + 1] += gradY
          positions[target * 2] -= gradX
          positions[target * 2 + 1] -= gradY
        }

        // Repulsion from uniformly sampled non-neighbours. Sampling rather than computing
        // all pairs is what keeps this linear in the number of edges instead of quadratic
        // in the number of points.
        for _ in 0..<parameters.negativeSamples {
          let other = Int(random.next() % UInt64(ids.count))
          guard other != source else { continue }
          dx = positions[source * 2] - positions[other * 2]
          dy = positions[source * 2 + 1] - positions[other * 2 + 1]
          squared = dx * dx + dy * dy

          let coefficient: Double
          if squared > 0 {
            coefficient = (2.0 * b) / ((0.001 + squared) * (a * pow(squared, b) + 1.0))
          } else {
            // Exactly coincident points need a shove in *some* direction or they stay stuck.
            coefficient = 0
            positions[source * 2] += alpha * 0.004
            continue
          }
          positions[source * 2] += clampValue(coefficient * dx, clamp) * alpha
          positions[source * 2 + 1] += clampValue(coefficient * dy, clamp) * alpha
        }
      }
    }

    return positionsAsPoints(positions, ids: ids)
  }

  /// Places a newly captured clip without disturbing anything already on the map.
  ///
  /// A full relayout on every copy would make the map unusable — positions would shift
  /// under the user constantly. Instead a new clip lands at the similarity-weighted centroid
  /// of its nearest neighbours, with a little jitter so identical clips do not stack into a
  /// single unclickable point. The periodic full relayout tidies up afterwards.
  public static func placeNewPoint(
    neighbours: [Neighbour],
    existing: [Int64: LayoutPoint],
    seed: UInt64,
    jitter: Double = 0.35
  ) -> LayoutPoint {
    var random = SplitMix64(seed: seed)
    var totalWeight = 0.0
    var x = 0.0
    var y = 0.0
    for neighbour in neighbours {
      guard let point = existing[neighbour.id] else { continue }
      let weight = Double(max(neighbour.similarity, 0))
      guard weight > 0 else { continue }
      x += point.x * weight
      y += point.y * weight
      totalWeight += weight
    }
    guard totalWeight > 0 else {
      // Nothing to anchor to — a first clip, or one unlike everything before it.
      return LayoutPoint(x: random.nextDouble(in: -10...10), y: random.nextDouble(in: -10...10))
    }
    return LayoutPoint(
      x: x / totalWeight + random.nextDouble(in: -jitter...jitter),
      y: y / totalWeight + random.nextDouble(in: -jitter...jitter)
    )
  }

  private static func positionsAsPoints(_ positions: [Double], ids: [Int64]) -> [Int64: LayoutPoint] {
    var result: [Int64: LayoutPoint] = [:]
    result.reserveCapacity(ids.count)
    for (index, id) in ids.enumerated() {
      result[id] = LayoutPoint(x: positions[index * 2], y: positions[index * 2 + 1])
    }
    return result
  }

  private static func clampValue(_ value: Double, _ limit: Double) -> Double {
    Swift.min(Swift.max(value, -limit), limit)
  }
}
