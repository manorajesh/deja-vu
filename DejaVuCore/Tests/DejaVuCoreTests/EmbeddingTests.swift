import Foundation
import Testing
@testable import DejaVuCore

private func text(_ string: String) -> ClipContent {
  ClipContent(pasteboardType: PasteboardType.string, value: Data(string.utf8))
}

@Suite("Text classification")
struct TextClassifierTests {
  @Test("structured tokens are recognised and kept out of the vector space", arguments: [
    ("550e8400-e29b-41d4-a716-446655440000", TextClass.uuid),
    ("a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0", TextClass.hash),
    ("0xdeadbeef", TextClass.hash),
    ("42", TextClass.number),
    ("-17.5e3", TextClass.number),
    ("dGhpcyBpcyBhIGxvbmcgYmFzZTY0IHN0cmluZyB5ZXM=", TextClass.base64),
    ("ok", TextClass.shortToken),
    ("", TextClass.empty)
  ])
  func structuredTokens(input: String, expected: TextClass) {
    let result = TextClassifier.classify(input)
    #expect(result.textClass == expected)
    #expect(result.embeddableText == nil, "\(expected) must never be embedded")
  }

  @Test("prose is embedded whole")
  func prose() {
    let result = TextClassifier.classify("the deployment failed because the certificate expired")
    #expect(result.textClass == .prose)
    #expect(result.embeddableText == "the deployment failed because the certificate expired")
  }

  @Test("code contributes its identifiers and drops its keywords")
  func code() {
    let result = TextClassifier.classify("""
      func parseHTTPResponse(from data: Data) throws -> Response {
        return try decoder.decode(Response.self, from: data)
      }
      """)
    #expect(result.textClass == .code)
    let embeddable = try! #require(result.embeddableText)
    // camelCase is split, so this matches prose that talks about parsing HTTP responses.
    #expect(embeddable.contains("parse"))
    #expect(embeddable.contains("http"))
    #expect(embeddable.contains("response"))
    // Keywords every file contains say nothing about this snippet.
    #expect(!embeddable.split(separator: " ").contains("func"))
    #expect(!embeddable.split(separator: " ").contains("return"))
  }

  @Test("a URL contributes readable path words, never its opaque parts")
  func urls() {
    let readable = TextClassifier.classify("https://github.com/manorajesh/deja-vu/pull/12")
    #expect(readable.textClass == .url)
    let words = try! #require(readable.embeddableText)
    #expect(words.contains("github"))
    #expect(words.contains("deja"))
    #expect(!words.contains("12"))

    // Nothing wordlike to say: not embedded.
    let opaque = TextClassifier.classify("https://t.co/a8f3c2")
    #expect(opaque.textClass == .url)
    #expect(opaque.embeddableText == nil)
  }

  @Test("file paths contribute their readable components")
  func filePaths() {
    let result = TextClassifier.classify("/Users/mano/code/deja-vu/DejaVuCore/Package.swift")
    #expect(result.textClass == .filePath)
    let words = try! #require(result.embeddableText)
    #expect(words.contains("code"))
    #expect(words.contains("swift"))
  }

  @Test("identifier splitting handles both conventions")
  func identifierSplitting() {
    #expect(TextClassifier.splitIdentifier("parseHTTPResponse") == ["parse", "http", "response"])
    #expect(TextClassifier.splitIdentifier("parse_http_response") == ["parse", "http", "response"])
    #expect(TextClassifier.splitIdentifier("clipID") == ["clip", "id"])
  }
}

@Suite("SimHash")
struct SimHashTests {
  @Test("the same text re-formatted is a near-duplicate")
  func reformattedTextIsNearDuplicate() {
    let original = "the deployment failed because the certificate expired on tuesday morning"
    let variants = [
      original + "   \n",                                                        // trailing whitespace
      "the deployment failed, because the certificate expired on tuesday morning.", // punctuation
      "The Deployment Failed Because The Certificate Expired On Tuesday Morning"    // capitalisation
    ]
    for variant in variants {
      #expect(SimHash.isNearDuplicate(SimHash.hash(original), SimHash.hash(variant)), "\(variant)")
    }
    #expect(SimHash.hash(original) == SimHash.hash(original))
  }

  @Test("reworded text is NOT merged, so it keeps its own position on the map")
  func rewordedTextIsNotMerged() {
    let original = SimHash.hash("the deployment failed because the certificate expired on tuesday morning")
    let reworded = SimHash.hash("the deployment failed because the certificate expired on tuesday evening")
    // Morning and evening are a real difference; giving them one shared vector would put
    // two genuinely different clips on top of each other.
    #expect(!SimHash.isNearDuplicate(original, reworded))
  }

  @Test("unrelated text is nowhere near")
  func unrelatedText() {
    let a = SimHash.hash("the deployment failed because the certificate expired")
    let b = SimHash.hash("remember to buy oat milk and a birthday card for sam")
    #expect(!SimHash.isNearDuplicate(a, b))
    // A random 64-bit pair differs in about half its bits.
    #expect(SimHash.distance(a, b) > 20)
  }

  @Test("word order matters, because shingles are pairs not bare words")
  func orderSensitivity() {
    let a = SimHash.hash("alpha beta gamma delta epsilon zeta")
    let b = SimHash.hash("zeta epsilon delta gamma beta alpha")
    #expect(!SimHash.isNearDuplicate(a, b))
  }
}

@Suite("Quantization")
struct QuantizationTests {
  @Test("int8 quantisation round-trips within its resolution")
  func int8RoundTrip() {
    let original = (0..<256).map { Float(sin(Double($0) * 0.1)) }
    let quantized = Quantizer.quantize(original)
    let restored = quantized.dequantized()
    #expect(restored.count == original.count)
    // One byte over the vector's range: error is bounded by half a step.
    let step = quantized.scale
    for (lhs, rhs) in zip(original, restored) {
      #expect(abs(lhs - rhs) <= step)
    }
    // And cosine similarity survives, which is the only thing actually used downstream.
    #expect(Quantizer.cosineSimilarity(Quantizer.normalize(original), Quantizer.normalize(restored)) > 0.999)
  }

  @Test("a constant vector round-trips instead of dividing by zero")
  func constantVector() {
    let flat = [Float](repeating: 0.25, count: 16)
    let restored = Quantizer.quantize(flat).dequantized()
    #expect(restored.allSatisfy { abs($0 - 0.25) < 1e-6 })
  }

  @Test("binary codes are one bit per dimension and rank like the real thing")
  func binaryCodes() {
    let vector = (0..<768).map { Float(sin(Double($0) * 0.37)) }
    let code = Quantizer.binarize(vector)
    #expect(code.count == 96)
    #expect(Quantizer.hammingDistance(code, code) == 0)

    let near = vector.enumerated().map { $1 + (($0 % 97 == 0) ? 0.9 : 0.001) }
    let far = (0..<768).map { Float(cos(Double($0) * 1.7)) }
    #expect(Quantizer.hammingDistance(code, Quantizer.binarize(near))
            < Quantizer.hammingDistance(code, Quantizer.binarize(far)))
  }
}

@Suite("Hashing embedder")
struct HashingEmbedderTests {
  let embedder = HashingEmbedder()

  @Test("is deterministic across calls")
  func deterministic() throws {
    let first = try embedder.embed(["the certificate expired"])
    let second = try embedder.embed(["the certificate expired"])
    #expect(first == second)
  }

  @Test("related texts sit closer together than unrelated ones")
  func relatedTextsCluster() throws {
    let vectors = try embedder.embedDocuments([
      "the tls certificate expired and the deployment failed",
      "deployment failed: expired tls certificate",
      "remember to buy oat milk and a birthday card"
    ])
    let related = Quantizer.cosineSimilarity(vectors[0], vectors[1])
    let unrelated = Quantizer.cosineSimilarity(vectors[0], vectors[2])
    #expect(related > unrelated)
    #expect(related > 0.3)
  }

  @Test("vectors are unit length, so a dot product is a cosine")
  func unitLength() throws {
    for vector in try embedder.embedDocuments(["alpha beta", "a much longer piece of text with many more words in it"]) {
      let magnitude = vector.reduce(Float(0)) { $0 + $1 * $1 }
      #expect(abs(magnitude - 1) < 1e-4)
    }
  }
}

@Suite("Embedding pipeline")
struct EmbeddingPipelineTests {
  @Test("routes structured tokens away from the embedder and embeds the rest")
  func routesAndEmbeds() async throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let prose = try store.insert(NewClip(contents: [text("the release notes mention a regression in search")]))
    let uuid = try store.insert(NewClip(contents: [text("550e8400-e29b-41d4-a716-446655440000")]))
    let sha = try store.insert(NewClip(contents: [text("a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0")]))

    let pipeline = EmbeddingPipeline(store: store, embedder: HashingEmbedder())
    let result = try await pipeline.drain()

    #expect(result.embedded == 1)
    #expect(result.skippedStructured == 2)
    #expect(try store.vector(for: prose) != nil)
    #expect(try store.vector(for: uuid) == nil)
    #expect(try store.clip(id: uuid)?.embedState == .skippedStructured)
    #expect(try store.clip(id: sha)?.textClass == TextClass.hash.rawValue)
    #expect(try store.pendingEmbeddingCount() == 0)
  }

  @Test("a near-duplicate reuses its neighbour's vector instead of being embedded")
  func reusesNeighbourVector() async throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let original = try store.insert(NewClip(contents: [
      text("the deployment failed because the certificate expired on tuesday morning")
    ]))
    let pipeline = EmbeddingPipeline(store: store, embedder: HashingEmbedder())
    _ = try await pipeline.drain()

    // Same text, re-copied from an app that added a trailing newline and a full stop.
    let edited = try store.insert(NewClip(contents: [
      text("The deployment failed because the certificate expired on tuesday morning.\n")
    ]))
    let second = try await pipeline.drain()

    #expect(second.reusedFromNeighbour == 1)
    #expect(second.embedded == 0)
    #expect(try store.clip(id: edited)?.embedState == .reusedNeighbour)
    // The reused vector is byte-identical to the neighbour's.
    #expect(try store.vector(for: edited)?.int8 == store.vector(for: original)?.int8)
  }

  @Test("a backfill is resumable: stopping mid-way leaves the rest pending")
  func resumableBackfill() async throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    for index in 0..<70 {
      _ = try store.insert(NewClip(contents: [text("distinct sentence number \(index) about widgets and sprockets")]))
    }
    let pipeline = EmbeddingPipeline(store: store, embedder: HashingEmbedder())

    // Stop after the first batch, as an on-battery check would.
    var batches = 0
    _ = try await pipeline.drain(shouldContinue: {
      defer { batches += 1 }
      return batches < 1
    })
    let remaining = try store.pendingEmbeddingCount()
    #expect(remaining > 0)
    #expect(remaining < 70)

    _ = try await pipeline.drain()
    #expect(try store.pendingEmbeddingCount() == 0)
  }

  @Test("recognised text arriving after capture puts an image clip back in the queue")
  func lateOCRReopensEmbedding() async throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    // An image clip is written before Vision finishes, so it starts with no text at all.
    let screenshot = try store.insert(NewClip(
      contents: [ClipContent(pasteboardType: PasteboardType.png, value: Data(repeating: 0x89, count: 64))]
    ))
    let pipeline = EmbeddingPipeline(store: store, embedder: HashingEmbedder())
    _ = try await pipeline.drain()
    // Nothing to embed yet.
    #expect(try store.clip(id: screenshot)?.embedState == .skippedStructured)
    #expect(try store.vector(for: screenshot) == nil)

    // Vision comes back.
    try store.setOCRText("fatal error: the tls certificate has expired", clipID: screenshot)
    #expect(try store.clip(id: screenshot)?.embedState == .pending)

    let result = try await pipeline.drain()
    #expect(result.embedded == 1)
    #expect(try store.vector(for: screenshot) != nil)
    // And the screenshot is now findable by the words in it.
    #expect(try store.search("certificate").map(\.clipID) == [screenshot])
  }

  @Test("changing the model invalidates every vector it produced")
  func modelChangeInvalidates() async throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    _ = try store.insert(NewClip(contents: [text("some ordinary prose about invoices and postage")]))
    _ = try await EmbeddingPipeline(store: store, embedder: HashingEmbedder(dimensions: 128)).drain()
    #expect(try store.allVectors().count == 1)

    let invalidated = try store.invalidateEmbeddings(notMatching: HashingEmbedder(dimensions: 256).modelVersion)
    #expect(invalidated > 0)
    #expect(try store.allVectors().isEmpty)
    #expect(try store.pendingEmbeddingCount() == 1)
  }
}
