import Accelerate
import Foundation

/// A vector reduced to one byte per dimension, plus the affine transform that undoes it.
public struct QuantizedVector: Sendable, Equatable {
  public let values: [Int8]
  public let scale: Float
  public let offset: Float

  public init(values: [Int8], scale: Float, offset: Float) {
    self.values = values
    self.scale = scale
    self.offset = offset
  }

  public var dimensions: Int { values.count }

  public func dequantized() -> [Float] {
    values.map { Float($0) * scale + offset }
  }

  public var data: Data { values.withUnsafeBufferPointer { Data(buffer: $0) } }

  public static func fromData(_ data: Data, scale: Float, offset: Float) -> QuantizedVector {
    QuantizedVector(values: data.map { Int8(bitPattern: $0) }, scale: scale, offset: offset)
  }
}

/// Both quantisations of every vector are stored.
///
/// The binary form is a sign bit per dimension — 96 bytes for a 768-dimension vector — and
/// is compared with XOR and a popcount, which is fast enough to sweep the entire archive.
/// The int8 form is 8× larger and much more accurate, and only ever touches the few hundred
/// candidates the binary pass survives. Neither is useful without the other.
public enum Quantizer {
  /// Per-vector scale and offset rather than a global one: embedding models produce
  /// vectors with quite different dynamic ranges, and a shared scale wastes most of the
  /// int8 range on the ones that happen to be flat.
  public static func quantize(_ vector: [Float]) -> QuantizedVector {
    guard !vector.isEmpty else { return QuantizedVector(values: [], scale: 1, offset: 0) }

    var minimum: Float = 0
    var maximum: Float = 0
    vDSP_minv(vector, 1, &minimum, vDSP_Length(vector.count))
    vDSP_maxv(vector, 1, &maximum, vDSP_Length(vector.count))

    let span = maximum - minimum
    // A constant vector has no range to spread over; store it as all-zero with the offset
    // carrying the value, so dequantising still round-trips.
    guard span > .ulpOfOne else {
      return QuantizedVector(values: [Int8](repeating: 0, count: vector.count), scale: 1, offset: minimum)
    }

    let scale = span / 255.0
    let offset = minimum + 128.0 * scale
    let values = vector.map { value -> Int8 in
      let scaled = ((value - offset) / scale).rounded()
      return Int8(max(-128, min(127, scaled)))
    }
    return QuantizedVector(values: values, scale: scale, offset: offset)
  }

  /// One bit per dimension: 1 where the component is positive.
  public static func binarize(_ vector: [Float]) -> Data {
    var bytes = [UInt8](repeating: 0, count: (vector.count + 7) / 8)
    for (index, value) in vector.enumerated() where value > 0 {
      bytes[index / 8] |= UInt8(1 << (7 - (index % 8)))
    }
    return Data(bytes)
  }

  /// Hamming distance between two binary codes — the coarse pass's whole ranking function.
  public static func hammingDistance(_ lhs: Data, _ rhs: Data) -> Int {
    guard lhs.count == rhs.count else { return Int.max }
    var total = 0
    lhs.withUnsafeBytes { left in
      rhs.withUnsafeBytes { right in
        let leftBytes = left.bindMemory(to: UInt8.self)
        let rightBytes = right.bindMemory(to: UInt8.self)
        for index in 0..<leftBytes.count {
          total += (leftBytes[index] ^ rightBytes[index]).nonzeroBitCount
        }
      }
    }
    return total
  }

  /// Unit-normalises in place, so that a dot product is a cosine similarity.
  public static func normalize(_ vector: [Float]) -> [Float] {
    var magnitude: Float = 0
    vDSP_svesq(vector, 1, &magnitude, vDSP_Length(vector.count))
    guard magnitude > .ulpOfOne else { return vector }
    var divisor = magnitude.squareRoot()
    var result = [Float](repeating: 0, count: vector.count)
    vDSP_vsdiv(vector, 1, &divisor, &result, 1, vDSP_Length(vector.count))
    return result
  }

  public static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Float {
    guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
    var dot: Float = 0
    vDSP_dotpr(lhs, 1, rhs, 1, &dot, vDSP_Length(lhs.count))
    return dot
  }
}
