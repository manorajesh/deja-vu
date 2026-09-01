import Foundation

/// How a stored payload was compressed.
///
/// The plan called for zstd. Apple's Compression framework does not ship zstd, and
/// vendoring it to gain a few percent over a hardware-tuned codec is a poor trade for a
/// codec that has to be correct forever. LZFSE is Apple's own, is competitive with zstd on
/// the markup blobs that matter here (HTML and RTF), and decodes faster.
///
/// Raw values are persisted — never renumber them.
public enum CompressionAlgorithm: Int, Sendable, CaseIterable {
  case none = 0
  case lzfse = 1
}

public enum Compressor {
  /// Below this, framing overhead and CPU outweigh any saving.
  static let minimumWorthwhileSize = 256
  /// Only accept the compressed form if it is meaningfully smaller.
  static let minimumRatio = 0.9

  /// Compresses only when it actually pays, and reports which algorithm to record.
  public static func compress(_ data: Data) -> (payload: Data, algorithm: CompressionAlgorithm) {
    guard data.count >= minimumWorthwhileSize else { return (data, .none) }
    guard let compressed = try? (data as NSData).compressed(using: .lzfse) as Data else {
      return (data, .none)
    }
    guard Double(compressed.count) < Double(data.count) * minimumRatio else {
      return (data, .none)
    }
    return (compressed, .lzfse)
  }

  public static func decompress(_ data: Data, algorithm: CompressionAlgorithm) throws -> Data {
    switch algorithm {
    case .none:
      return data
    case .lzfse:
      return try (data as NSData).decompressed(using: .lzfse) as Data
    }
  }
}
