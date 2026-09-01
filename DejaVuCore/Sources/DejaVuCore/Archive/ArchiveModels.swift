import Foundation

/// Which tier a clip lives in.
///
/// The distinction is behavioural, not physical: both tiers are rows in the same table.
/// `hot` is the recent window the popup reads and is capped exactly as upstream Maccy caps
/// it; `archived` is everything else and grows without limit. Normalisation — dropping
/// redundant TIFFs, compressing markup, moving big payloads to the blob store — happens on
/// the transition between the two, never on the capture path.
///
/// Raw values are persisted; never renumber.
public enum ClipTier: Int, Sendable, CaseIterable {
  case hot = 0
  case archived = 1
}

/// Whether a content payload is stored inline in the row or in the attached blob database.
public enum ContentStorage: Int, Sendable {
  case inline = 0
  case blob = 1
}

/// Text and visual vectors are *not* in the same space. They are never concatenated,
/// averaged, or compared with each other — the graph combines them as separately weighted
/// edge sources. The `kind` column exists to make that impossible to get wrong by accident.
public enum VectorKind: String, Sendable, CaseIterable {
  case text
  case visual
}

/// Where a clip is in the embedding pipeline. Doubles as the resumable checkpoint for
/// backfilling an imported history.
public enum EmbedState: Int, Sendable {
  case pending = 0
  case embedded = 1
  /// Classified as structured (a UUID, a SHA, a bare path) and deliberately not embedded.
  /// Embedding these produces dense meaningless clusters that crowd out real structure.
  case skippedStructured = 2
  /// Near-duplicate of another clip; reuses that clip's vector rather than computing one.
  case reusedNeighbour = 3
  case failed = 4
}

/// How aggressively a clip's images have been re-encoded by the tiering job.
/// Re-encoding is irreversible, so this records what has already happened.
public enum ImageTier: Int, Sendable {
  case original = 0
  case downscaled = 1   // long edge <= 2048
  case thumbnail = 2    // long edge <= 512
}

/// A clip's row in `clips`, without any content.
public struct ClipRecord: Sendable, Equatable {
  public var id: Int64
  public var firstCopiedAt: Date
  public var lastCopiedAt: Date
  public var copyCount: Int
  public var sourceAppBundleID: String?
  public var pinned: Bool
  /// SHA-256 of the plain text only, so dedupe works regardless of which rich types
  /// happened to be on the pasteboard.
  public var contentHash: Data?
  public var tier: ClipTier
  public var title: String
  public var embedState: EmbedState
  public var textClass: String?
  public var simhash: Int64?
  public var imageTier: ImageTier

  public init(
    id: Int64 = 0,
    firstCopiedAt: Date,
    lastCopiedAt: Date,
    copyCount: Int = 1,
    sourceAppBundleID: String? = nil,
    pinned: Bool = false,
    contentHash: Data? = nil,
    tier: ClipTier = .hot,
    title: String = "",
    embedState: EmbedState = .pending,
    textClass: String? = nil,
    simhash: Int64? = nil,
    imageTier: ImageTier = .original
  ) {
    self.id = id
    self.firstCopiedAt = firstCopiedAt
    self.lastCopiedAt = lastCopiedAt
    self.copyCount = copyCount
    self.sourceAppBundleID = sourceAppBundleID
    self.pinned = pinned
    self.contentHash = contentHash
    self.tier = tier
    self.title = title
    self.embedState = embedState
    self.textClass = textClass
    self.simhash = simhash
    self.imageTier = imageTier
  }

  init(row: SQLiteRow) {
    id = row.int("id") ?? 0
    firstCopiedAt = row.date("first_copied_at") ?? .distantPast
    lastCopiedAt = row.date("last_copied_at") ?? .distantPast
    copyCount = Int(row.int("copy_count") ?? 1)
    sourceAppBundleID = row.string("source_app_bundle_id")
    pinned = row.bool("pinned") ?? false
    contentHash = row.data("content_hash")
    tier = ClipTier(rawValue: Int(row.int("tier") ?? 0)) ?? .hot
    title = row.string("title") ?? ""
    embedState = EmbedState(rawValue: Int(row.int("embed_state") ?? 0)) ?? .pending
    textClass = row.string("text_class")
    simhash = row.int("simhash")
    imageTier = ImageTier(rawValue: Int(row.int("image_tier") ?? 0)) ?? .original
  }
}

/// One pasteboard representation of a clip, decrypted.
public struct ClipContent: Sendable, Equatable {
  public var pasteboardType: String
  public var value: Data

  public init(pasteboardType: String, value: Data) {
    self.pasteboardType = pasteboardType
    self.value = value
  }
}

/// A quantised embedding.
///
/// Both quantisations are kept: the binary form drives a cheap XOR+popcount coarse pass
/// over the whole archive, and the int8 form reranks the few hundred survivors.
public struct ClipVector: Sendable, Equatable {
  public var clipID: Int64
  public var kind: VectorKind
  public var modelVersion: String
  public var prefixVersion: String
  public var dims: Int
  public var int8: [Int8]
  public var scale: Float
  public var offset: Float
  public var binary: Data

  public init(
    clipID: Int64,
    kind: VectorKind,
    modelVersion: String,
    prefixVersion: String,
    dims: Int,
    int8: [Int8],
    scale: Float,
    offset: Float,
    binary: Data
  ) {
    self.clipID = clipID
    self.kind = kind
    self.modelVersion = modelVersion
    self.prefixVersion = prefixVersion
    self.dims = dims
    self.int8 = int8
    self.scale = scale
    self.offset = offset
    self.binary = binary
  }
}

/// A node as the graph view sees it: position, time, provenance — and no content.
/// The graph never reads a payload until a node is actually selected.
public struct ClipProjection: Sendable, Equatable {
  public var clipID: Int64
  public var timestamp: Date
  public var sourceAppBundleID: String?
  public var x: Double
  public var y: Double
  public var title: String
  public var hasImage: Bool
}
