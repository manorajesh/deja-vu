import Foundation

/// 64-bit SimHash over word shingles, for near-duplicate detection.
///
/// A clipboard history is extraordinarily repetitive: the same snippet re-copied with one
/// word changed, the same error re-pasted from a scrolled terminal. Exact hashing misses
/// all of it. Catching near-duplicates and reusing the neighbour's vector typically removes
/// a third to a half of the embedding work, which is the difference between a backfill that
/// finishes overnight and one that does not.
public enum SimHash {
  /// Overlapping word pairs. Shingles rather than bare words so that word *order* matters —
  /// otherwise two texts with the same vocabulary in a different order collide.
  static func shingles(of text: String, size: Int = 2) -> [String] {
    let words = text
      .lowercased()
      .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
      .map(String.init)
    guard words.count >= size else { return words }
    return (0...(words.count - size)).map { words[$0..<($0 + size)].joined(separator: " ") }
  }

  public static func hash(_ text: String) -> Int64 {
    let tokens = shingles(of: text)
    guard !tokens.isEmpty else { return 0 }

    var counters = [Int](repeating: 0, count: 64)
    for token in tokens {
      let tokenHash = fnv1a(token)
      for bit in 0..<64 {
        counters[bit] += (tokenHash >> UInt64(bit)) & 1 == 1 ? 1 : -1
      }
    }

    var result: UInt64 = 0
    for bit in 0..<64 where counters[bit] > 0 {
      result |= (1 << UInt64(bit))
    }
    return Int64(bitPattern: result)
  }

  /// Number of differing bits. Two texts within ~3 bits of each other are, in practice,
  /// the same text with an edit.
  public static func distance(_ lhs: Int64, _ rhs: Int64) -> Int {
    (UInt64(bitPattern: lhs) ^ UInt64(bitPattern: rhs)).nonzeroBitCount
  }

  /// The threshold at which a clip reuses its neighbour's vector rather than being embedded.
  ///
  /// Deliberately tight, and worth being precise about what it actually catches. Measured
  /// over a twelve-word sentence: differences in whitespace, punctuation and capitalisation
  /// score 0 and are caught; one word replaced scores about 6, and a single typo about 14,
  /// so neither is. Unrelated text sits near 32, which is what a random 64-bit hash pair
  /// should give.
  ///
  /// So this stage merges *re-formatted* copies of the same text — the same snippet
  /// re-copied from a different app, with or without a trailing newline — and nothing else.
  /// Loosening it far enough to absorb reworded text would start placing genuinely
  /// different clips at identical positions on the map, and a wrong position is a worse
  /// outcome than the compute it would save.
  public static let nearDuplicateThreshold = 3

  public static func isNearDuplicate(_ lhs: Int64, _ rhs: Int64) -> Bool {
    distance(lhs, rhs) <= nearDuplicateThreshold
  }

  /// FNV-1a, chosen because it is stable across processes and OS versions. A hash used to
  /// decide near-duplicates gets persisted, so `Hasher` — which is seeded per-process — is
  /// unusable here.
  private static func fnv1a(_ string: String) -> UInt64 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in string.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x1000_0000_01b3
    }
    return hash
  }
}
