import Accelerate
import Foundation

public struct Neighbour: Sendable, Equatable {
  public let id: Int64
  public let similarity: Float

  public init(id: Int64, similarity: Float) {
    self.id = id
    self.similarity = similarity
  }
}

/// One undirected edge of the similarity graph.
public struct GraphEdge: Sendable, Equatable {
  public let source: Int64
  public let target: Int64
  public let weight: Float
}

/// A dense block of unit-normalised vectors, laid out row-major for BLAS.
public struct VectorMatrix {
  public let ids: [Int64]
  public let dimensions: Int
  /// `count * dimensions` floats, row-major.
  public var storage: [Float]

  public var count: Int { ids.count }

  public init(ids: [Int64], dimensions: Int, storage: [Float]) {
    self.ids = ids
    self.dimensions = dimensions
    self.storage = storage
  }

  /// Dequantises stored vectors and re-normalises, so a dot product is a cosine.
  ///
  /// Vectors of a different width are dropped rather than padded: a dimension mismatch
  /// means a different model, and silently comparing across models produces a map that
  /// looks plausible and is meaningless.
  public init(vectors: [ClipVector]) {
    guard let dimensions = vectors.first?.dims, dimensions > 0 else {
      self.init(ids: [], dimensions: 0, storage: [])
      return
    }
    let usable = vectors.filter { $0.dims == dimensions && $0.int8.count == dimensions }
    var storage = [Float](repeating: 0, count: usable.count * dimensions)
    for (row, vector) in usable.enumerated() {
      let restored = Quantizer.normalize(
        QuantizedVector(values: vector.int8, scale: vector.scale, offset: vector.offset).dequantized()
      )
      storage.replaceSubrange((row * dimensions)..<((row + 1) * dimensions), with: restored)
    }
    self.init(ids: usable.map(\.clipID), dimensions: dimensions, storage: storage)
  }

  public func row(_ index: Int) -> [Float] {
    Array(storage[(index * dimensions)..<((index + 1) * dimensions)])
  }

  /// A `dimensions × count` copy, which is the right-hand operand of every similarity
  /// block. Built once per graph build and thrown away with it: it doubles peak memory for
  /// the duration, which is the price of not transposing inside the inner loop.
  func transposed() -> [Float] {
    var result = [Float](repeating: 0, count: storage.count)
    guard count > 0, dimensions > 0 else { return result }
    storage.withUnsafeBufferPointer { source in
      result.withUnsafeMutableBufferPointer { destination in
        vDSP_mtrans(
          source.baseAddress!, 1,
          destination.baseAddress!, 1,
          vDSP_Length(dimensions), vDSP_Length(count)
        )
      }
    }
    return result
  }
}

public enum KNN {
  /// Similarities below this are not edges. Without a floor every clip is connected to
  /// every other clip at some tiny weight, the layout collapses into one blob, and
  /// genuinely unrelated clips get pulled together — so unrelated clips must be allowed to
  /// stay disconnected.
  public static let defaultSimilarityFloor: Float = 0.25
  public static let defaultK = 12

  /// Exact k-nearest-neighbours by blocked matrix multiply.
  ///
  /// Brute force on purpose. An approximate index is not worth its complexity below roughly
  /// half a million vectors, and `sqlite-vec` is there if that ever changes. The blocking is
  /// what makes it practical: the full similarity matrix for 100k clips would be 40GB, so
  /// rows are processed in bands whose similarity block fits comfortably in memory, and only
  /// the top k of each row is kept.
  public static func neighbours(
    in matrix: VectorMatrix,
    k: Int = defaultK,
    floor: Float = defaultSimilarityFloor,
    blockRows: Int = 128
  ) -> [Int64: [Neighbour]] {
    let count = matrix.count
    guard count > 1, matrix.dimensions > 0 else { return [:] }

    let dimensions = matrix.dimensions
    var results: [Int64: [Neighbour]] = [:]
    results.reserveCapacity(count)

    var block = [Float](repeating: 0, count: blockRows * count)
    let transposed = matrix.transposed()

    var start = 0
    while start < count {
      let rows = Swift.min(blockRows, count - start)
      matrix.storage.withUnsafeBufferPointer { source in
        transposed.withUnsafeBufferPointer { right in
          block.withUnsafeMutableBufferPointer { destination in
            // block(rows × count) = A_rows(rows × d) · Aᵀ(d × count)
            // Every similarity from this band of rows to every vector, in one call.
            vDSP_mmul(
              source.baseAddress! + start * dimensions, 1,
              right.baseAddress!, 1,
              destination.baseAddress!, 1,
              vDSP_Length(rows), vDSP_Length(count), vDSP_Length(dimensions)
            )
          }
        }
      }

      for localRow in 0..<rows {
        let globalRow = start + localRow
        var best: [Neighbour] = []
        best.reserveCapacity(k + 1)
        let rowOffset = localRow * count

        for column in 0..<count where column != globalRow {
          let similarity = block[rowOffset + column]
          guard similarity >= floor else { continue }
          if best.count < k {
            best.append(Neighbour(id: matrix.ids[column], similarity: similarity))
            if best.count == k { best.sort { $0.similarity > $1.similarity } }
          } else if similarity > best[k - 1].similarity {
            // Insertion into a k-sized sorted list beats sorting n candidates per row.
            best[k - 1] = Neighbour(id: matrix.ids[column], similarity: similarity)
            var index = k - 1
            while index > 0, best[index].similarity > best[index - 1].similarity {
              best.swapAt(index, index - 1)
              index -= 1
            }
          }
        }
        if best.count < k { best.sort { $0.similarity > $1.similarity } }
        results[matrix.ids[globalRow]] = best
      }
      start += rows
    }
    return results
  }

  /// Collapses the directed k-NN lists into undirected edges.
  ///
  /// k-NN is asymmetric — a hub clip appears in many lists without those clips appearing in
  /// its own — so an edge is kept if *either* endpoint nominated the other, and takes the
  /// stronger of the two weights.
  public static func symmetrize(_ neighbours: [Int64: [Neighbour]]) -> [GraphEdge] {
    var weights: [Edge: Float] = [:]
    for (source, list) in neighbours {
      for neighbour in list {
        let key = Edge(source, neighbour.id)
        weights[key] = Swift.max(weights[key] ?? 0, neighbour.similarity)
      }
    }
    return weights
      .map { GraphEdge(source: $0.key.low, target: $0.key.high, weight: $0.value) }
      .sorted { ($0.source, $0.target) < ($1.source, $1.target) }
  }

  private struct Edge: Hashable {
    let low: Int64
    let high: Int64
    init(_ lhs: Int64, _ rhs: Int64) {
      low = Swift.min(lhs, rhs)
      high = Swift.max(lhs, rhs)
    }
  }

  /// Two-stage search for one query vector.
  ///
  /// The binary codes are a sign bit per dimension — 96 bytes for a 768-dimension vector —
  /// so the coarse pass sweeps the whole archive with XOR and popcount. Only the survivors
  /// are scored against the int8 vectors, which is 8× the bytes and far more accurate.
  /// Doing the accurate pass on everything would be pointlessly slow; doing only the coarse
  /// pass would rank badly.
  public static func search(
    query: [Float],
    binaryCodes: [(clipID: Int64, code: Data)],
    matrix: VectorMatrix,
    limit: Int = 50,
    coarseCandidates: Int = 400
  ) -> [Neighbour] {
    guard !query.isEmpty, matrix.count > 0 else { return [] }
    let normalizedQuery = Quantizer.normalize(query)
    let queryCode = Quantizer.binarize(normalizedQuery)

    var coarse: [(id: Int64, distance: Int)] = []
    coarse.reserveCapacity(binaryCodes.count)
    for entry in binaryCodes where entry.code.count == queryCode.count {
      coarse.append((entry.clipID, Quantizer.hammingDistance(queryCode, entry.code)))
    }
    guard !coarse.isEmpty else { return [] }
    coarse.sort { $0.distance < $1.distance }

    var rowByID: [Int64: Int] = [:]
    for (index, id) in matrix.ids.enumerated() { rowByID[id] = index }

    var reranked: [Neighbour] = []
    for candidate in coarse.prefix(coarseCandidates) {
      guard let row = rowByID[candidate.id] else { continue }
      reranked.append(Neighbour(
        id: candidate.id,
        similarity: Quantizer.cosineSimilarity(normalizedQuery, matrix.row(row))
      ))
    }
    reranked.sort { $0.similarity > $1.similarity }
    return Array(reranked.prefix(limit))
  }
}
