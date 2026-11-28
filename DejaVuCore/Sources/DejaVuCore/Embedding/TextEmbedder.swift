import Accelerate
import Foundation

/// Task prefixes.
///
/// Instruction-tuned embedding models — EmbeddingGemma and Qwen3-Embedding alike — expect a
/// task prefix and lose measurable quality without one. The important property is not which
/// prefix is chosen but that the *same* one is used forever: a clip embedded with one prefix
/// and a query embedded with another do not live in comparable spaces. The chosen prefix is
/// therefore recorded per vector as `prefix_version`, so a change becomes a visible
/// re-embed rather than a silent degradation.
public enum EmbeddingPrefix {
  /// Applied to everything stored in the archive.
  public static let document = "title: none | text: "
  /// Applied to the query in the graph's search box, and to nothing else.
  public static let query = "task: search result | query: "
  /// Bump only when the strings above change.
  public static let version = "v1"
}

public protocol TextEmbedder: Sendable {
  /// Recorded per vector. Changing the model must change this, or stale vectors will be
  /// silently compared against fresh ones.
  var modelVersion: String { get }
  var dimensions: Int { get }
  /// Below this cosine, two clips are not related enough for a graph edge or a search
  /// highlight. It belongs to the model: each one spreads unrelated text differently.
  var similarityFloor: Float { get }
  /// Embeds a batch of already-prefixed texts. Results are unit-normalised, so a dot
  /// product is a cosine similarity. An empty vector means that one text could not be
  /// embedded; the rest of the batch is still good.
  func embed(_ texts: [String]) throws -> [[Float]]
}

public extension TextEmbedder {
  var similarityFloor: Float { KNN.defaultSimilarityFloor }

  func embedDocuments(_ texts: [String]) throws -> [[Float]] {
    try embed(texts.map { EmbeddingPrefix.document + $0 })
  }

  func embedQuery(_ text: String) throws -> [Float] {
    try embed([EmbeddingPrefix.query + text]).first ?? []
  }
}

/// A deterministic, offline, dependency-free embedder built on random indexing.
///
/// **The fallback, not the default.** `AppleSentenceEmbedder` is what the app runs; this
/// remains for machines without the sentence model and for tests that need determinism. It
/// captures lexical overlap — texts sharing words and word pairs land near each other —
/// which is enough to exercise the whole pipeline end to end and to validate whether the
/// spatial metaphor is worth anything, but it does not capture meaning. "cat" and "feline"
/// are as far apart as "cat" and "hydraulics".
///
/// The intended replacement is EmbeddingGemma-300M, which is Matryoshka-trained so its
/// vectors can be truncated by age exactly the way images are tiered. Two things have to be
/// settled first, neither of which is a coding problem: Gemma ships under Google's own
/// terms rather than Apache or MIT, so those terms have to be read before weights are
/// bundled; and if they do not work, Qwen3-Embedding-0.6B is Apache 2.0. Swapping either in
/// means conforming to `TextEmbedder` and bumping `modelVersion` — nothing else in the
/// pipeline changes.
public struct HashingEmbedder: TextEmbedder {
  public let modelVersion: String
  public let dimensions: Int
  /// How many output dimensions each feature contributes to. More projections means less
  /// collision noise and more work per token; 4 is the usual sweet spot for random indexing.
  private let projections: Int

  public init(dimensions: Int = 256, projections: Int = 4) {
    self.dimensions = dimensions
    self.projections = projections
    self.modelVersion = "hashing-v1-d\(dimensions)"
  }

  public func embed(_ texts: [String]) throws -> [[Float]] {
    texts.map(embedOne)
  }

  private func embedOne(_ text: String) -> [Float] {
    var accumulator = [Float](repeating: 0, count: dimensions)
    // Strip the task prefix before extracting features.
    //
    // A real instruction-tuned model *needs* the prefix — it changes what the model
    // computes. This one is a bag of hashed n-grams, so a constant prefix is pure noise
    // that dilutes every vector, and worse, the document and query prefixes differ, so
    // keeping them would push every query away from every document it should match.
    let features = Self.features(of: Self.strippingPrefix(text))
    guard !features.isEmpty else { return accumulator }

    for (feature, count) in features {
      // Sublinear term frequency: the twentieth occurrence of a word says much less than
      // the second, and without damping a repeated token dominates the whole vector.
      let weight = 1 + log(Float(count))
      var hash = Self.fnv1a(feature)
      for _ in 0..<projections {
        let index = Int(hash % UInt64(dimensions))
        let sign: Float = (hash >> 63) & 1 == 1 ? 1 : -1
        accumulator[index] += weight * sign
        hash = hash &* 0x1000_0000_01b3 &+ 0x9e37_79b9_7f4a_7c15
      }
    }
    return Quantizer.normalize(accumulator)
  }

  /// Word unigrams, word bigrams, and character 4-grams.
  ///
  /// The character n-grams are what make this robust to the things a clipboard is full of:
  /// typos, truncation, and identifiers that differ only in a suffix.
  static func features(of text: String) -> [String: Int] {
    var counts: [String: Int] = [:]
    let lowered = text.lowercased()
    let words = lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }).map(String.init)

    for word in words where word.count >= 2 {
      counts["w:" + word, default: 0] += 1
    }
    if words.count >= 2 {
      for index in 0..<(words.count - 1) {
        counts["b:" + words[index] + " " + words[index + 1], default: 0] += 1
      }
    }
    // Bounded so a pathological paste does not turn into a million features.
    let characters = Array(lowered.prefix(4_000))
    if characters.count >= 4 {
      for index in 0...(characters.count - 4) {
        counts["c:" + String(characters[index..<(index + 4)]), default: 0] += 1
      }
    }
    return counts
  }

  static func strippingPrefix(_ text: String) -> String {
    for prefix in [EmbeddingPrefix.document, EmbeddingPrefix.query] where text.hasPrefix(prefix) {
      return String(text.dropFirst(prefix.count))
    }
    return text
  }

  static func fnv1a(_ string: String) -> UInt64 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in string.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x1000_0000_01b3
    }
    return hash
  }
}
