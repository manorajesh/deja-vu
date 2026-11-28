import Foundation

/// What one pass of the pipeline did. Useful for a progress UI and for judging whether the
/// dedupe stages are earning their keep.
public struct EmbeddingBatchResult: Sendable, Equatable {
  public var embedded: Int = 0
  public var reusedFromNeighbour: Int = 0
  public var skippedStructured: Int = 0
  public var failed: Int = 0

  public var processed: Int { embedded + reusedFromNeighbour + skippedStructured + failed }

  static func + (lhs: Self, rhs: Self) -> Self {
    EmbeddingBatchResult(
      embedded: lhs.embedded + rhs.embedded,
      reusedFromNeighbour: lhs.reusedFromNeighbour + rhs.reusedFromNeighbour,
      skippedStructured: lhs.skippedStructured + rhs.skippedStructured,
      failed: lhs.failed + rhs.failed
    )
  }
}

/// Turns clips into vectors, in the background, cheaply.
///
/// The order of the stages is the design. Each one exists to keep work away from the
/// embedder, which is by far the most expensive thing here:
///
/// 1. **Classify and route.** Structured tokens — UUIDs, hashes, base64, bare numbers — are
///    never embedded. They are still stored and still searchable; they simply take their
///    graph edges from time and source app.
/// 2. **Near-duplicate detection.** A clip within a few SimHash bits of one already embedded
///    reuses that vector outright.
/// 3. **Embed** whatever survives, in batches.
///
/// An actor rather than a queue: the pipeline owns its own progress state, and the only
/// thing it shares with the rest of the app is the store, which does its own serialisation.
public actor EmbeddingPipeline {
  public let store: ArchiveStore
  public let embedder: any TextEmbedder
  public private(set) var isRunning = false

  /// Batch size. Large enough to amortise a model invocation, small enough that stopping
  /// between batches feels immediate and a transaction never grows unwieldy.
  public static let batchSize = 32

  public init(store: ArchiveStore, embedder: any TextEmbedder) {
    self.store = store
    self.embedder = embedder
  }

  /// Runs a single batch. Returns nil when there is nothing left to do.
  @discardableResult
  public func processBatch(limit: Int = EmbeddingPipeline.batchSize) throws -> EmbeddingBatchResult? {
    let pending = try store.pendingEmbeddings(limit: limit)
    guard !pending.isEmpty else { return nil }

    var result = EmbeddingBatchResult()
    var toEmbed: [(clipID: Int64, text: String, simhash: Int64, textClass: TextClass)] = []

    for item in pending {
      let classification = TextClassifier.classify(item.text)
      guard let embeddable = classification.embeddableText else {
        try store.setEmbedState(
          .skippedStructured,
          textClass: classification.textClass,
          simhash: item.text.isEmpty ? nil : SimHash.hash(item.text),
          clipID: item.clipID
        )
        result.skippedStructured += 1
        continue
      }

      let simhash = SimHash.hash(embeddable)
      if let neighbour = try store.nearDuplicate(of: simhash, excluding: item.clipID) {
        try store.copyVector(from: neighbour, to: item.clipID)
        try store.setEmbedState(
          .reusedNeighbour,
          textClass: classification.textClass,
          simhash: simhash,
          clipID: item.clipID
        )
        result.reusedFromNeighbour += 1
        continue
      }

      toEmbed.append((item.clipID, embeddable, simhash, classification.textClass))
    }

    guard !toEmbed.isEmpty else { return result }

    do {
      let vectors = try embedder.embedDocuments(toEmbed.map(\.text))
      for (index, candidate) in toEmbed.enumerated() {
        guard index < vectors.count, !vectors[index].isEmpty else {
          // The model could not represent this one text. It still reaches the map through
          // the clips copied around it, like a structured token.
          try store.setEmbedState(
            .failed,
            textClass: candidate.textClass,
            simhash: candidate.simhash,
            clipID: candidate.clipID
          )
          result.failed += 1
          continue
        }
        let raw = vectors[index]
        let quantized = Quantizer.quantize(raw)
        try store.storeVector(ClipVector(
          clipID: candidate.clipID,
          kind: .text,
          modelVersion: embedder.modelVersion,
          prefixVersion: EmbeddingPrefix.version,
          dims: raw.count,
          int8: quantized.values,
          scale: quantized.scale,
          offset: quantized.offset,
          binary: Quantizer.binarize(raw)
        ))
        try store.setEmbedState(
          .embedded,
          textClass: candidate.textClass,
          simhash: candidate.simhash,
          clipID: candidate.clipID
        )
        result.embedded += 1
      }
    } catch {
      // A failed batch marks its clips rather than retrying forever; the alternative is a
      // pipeline that wedges on one pathological clip and never reaches the rest.
      for candidate in toEmbed {
        try? store.setEmbedState(
          .failed,
          textClass: candidate.textClass,
          simhash: candidate.simhash,
          clipID: candidate.clipID
        )
        result.failed += 1
      }
    }

    return result
  }

  /// Drains the queue.
  ///
  /// `shouldContinue` is checked between batches so a backfill yields promptly when the
  /// machine goes on battery or the user quits, and `onProgress` reports after each batch
  /// because a full backfill of an imported history is a minutes-long operation that must
  /// not look like a hang.
  @discardableResult
  public func drain(
    shouldContinue: @Sendable () -> Bool = { true },
    onProgress: (@Sendable (EmbeddingBatchResult, Int) -> Void)? = nil
  ) throws -> EmbeddingBatchResult {
    guard !isRunning else { return EmbeddingBatchResult() }
    isRunning = true
    defer { isRunning = false }

    var total = EmbeddingBatchResult()
    while shouldContinue() {
      guard let batch = try processBatch() else { break }
      total = total + batch
      onProgress?(total, try store.pendingEmbeddingCount())
    }
    return total
  }

  /// Embeds a search query in the same space as the archive.
  ///
  /// This is what makes query-as-marker possible: the query gets a position on the map, so
  /// the user sees *where* it lands rather than only what matched.
  public func embedQuery(_ text: String) throws -> [Float] {
    try embedder.embedQuery(text)
  }
}
