import CoreGraphics
import Foundation
import ImageIO
import NaturalLanguage
import Vision

/// The real text embedder: Apple's on-device sentence embedding.
///
/// Chosen over the alternatives by measurement rather than by reputation. On a set of
/// clipboard-shaped pairs (an error and its stack trace, a recipe and an unrelated
/// sentence, two emails saying the same thing differently) it separated related from
/// unrelated text by a mean cosine margin of 0.44, against 0.20 for mean-pooled
/// `NLContextualEmbedding` — whose vectors all sit in a narrow cone, so even unrelated
/// text scores 0.7 — and against 0 for the hashing placeholder on anything not sharing
/// words. Mixing the hashing vector in as a lexical component lowered the margin at every
/// weight tried, so it is not mixed in.
///
/// It ships with macOS, so there is nothing to bundle and no licence to read, and it runs
/// in well under a millisecond per clip. macOS 27's FoundationModels adds language models
/// but no embedding API, so this remains the newest on-device option.
///
/// One model, one space: the English model is used for all text. Apple's per-language
/// sentence models are separate spaces, and comparing a French vector against an English
/// one produces a map that looks plausible and means nothing.
public final class AppleSentenceEmbedder: TextEmbedder, @unchecked Sendable {
  public let modelVersion: String
  public let dimensions: Int
  /// Measured: unrelated clipboard text lands at 0.0–0.3, related at 0.3–0.9.
  public var similarityFloor: Float { 0.32 }

  private let embedding: NLEmbedding
  // NLEmbedding makes no thread-safety promise, and the pipeline actor and the graph's
  // query path both use it.
  private let lock = NSLock()

  /// Long inputs are cut here. The model reads sentences; past a couple of thousand
  /// characters the vector stops getting more accurate and starts getting slower, and the
  /// opening of a clip is what identifies it anyway.
  static let maximumCharacters = 2_000

  public init?() {
    guard let embedding = NLEmbedding.sentenceEmbedding(for: .english) else { return nil }
    self.embedding = embedding
    self.dimensions = embedding.dimension
    self.modelVersion = "apple-nl-sentence-en-r\(embedding.revision)-d\(embedding.dimension)"
  }

  /// Returns an empty vector for text the model cannot represent (no known words at all),
  /// rather than throwing — one unrepresentable clip must not fail the batch around it.
  public func embed(_ texts: [String]) throws -> [[Float]] {
    lock.lock(); defer { lock.unlock() }
    return texts.map { raw in
      // Not an instruction-tuned model: the task prefixes are noise to it, and the query
      // and document prefixes differ, which would push every query away from its matches.
      let text = HashingEmbedder.strippingPrefix(raw)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { return [] }
      let clipped = text.count > Self.maximumCharacters ? String(text.prefix(Self.maximumCharacters)) : text
      guard let vector = embedding.vector(for: clipped) else { return [] }
      return Quantizer.normalize(vector.map(Float.init))
    }
  }

  /// The best text embedder this machine can run. The sentence model is part of macOS and
  /// is essentially always present; the hashing embedder remains as a fallback so the map
  /// degrades to lexical rather than disappearing.
  public static func best() -> any TextEmbedder {
    AppleSentenceEmbedder() ?? HashingEmbedder()
  }
}

/// Turns images into vectors.
///
/// Image vectors live in their own space and are never compared with text vectors — they
/// are a second, separately weighted source of graph edges.
public protocol ImageEmbedder: Sendable {
  var modelVersion: String { get }
  /// Below this, two images are not considered related enough for an edge.
  var similarityFloor: Float { get }
  /// Returns nil for data that is not a decodable image.
  func embed(imageData: Data) throws -> [Float]?
}

/// Vision's image feature print: a 768-dimension, unit-length descriptor of what an image
/// looks like, computed on-device.
///
/// Measured on real images: photographs of related scenes score 0.8–0.97, unrelated ones
/// around 0.3. Screenshots of text all look alike to it (~0.6 whatever they say), which is
/// why the floor sits above that — a screenshot's *meaning* reaches the map through its
/// recognised text, and its pixels only add edges between images that genuinely look alike.
public struct VisionFeaturePrintEmbedder: ImageEmbedder {
  public let modelVersion: String
  public var similarityFloor: Float { 0.72 }
  /// Feature prints are computed on a downsampled copy. The descriptor is resolution
  /// independent, and decoding a 6K screenshot at full size to produce 768 numbers is waste.
  static let maximumPixelSize = 640

  public init() {
    modelVersion = "vision-featureprint-r\(VNGenerateImageFeaturePrintRequest.defaultRevision)"
  }

  public func embed(imageData: Data) throws -> [Float]? {
    guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.maximumPixelSize
          ] as CFDictionary) else {
      return nil
    }
    let request = VNGenerateImageFeaturePrintRequest()
    try VNImageRequestHandler(cgImage: image).perform([request])
    guard let observation = request.results?.first,
          observation.elementType == .float else {
      return nil
    }
    let vector: [Float] = observation.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    guard vector.count == observation.elementCount, !vector.isEmpty else { return nil }
    return Quantizer.normalize(vector)
  }
}
