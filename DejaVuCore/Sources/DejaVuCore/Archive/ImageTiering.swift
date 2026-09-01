import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// When and how hard to re-encode stored images.
///
/// Re-encoding is irreversible, which is why the thresholds are generous and why the
/// exemptions below are not optional.
public struct ImageTieringPolicy: Sendable {
  public var downscaleAfter: TimeInterval
  public var thumbnailAfter: TimeInterval
  public var downscaleMaxEdge: Int
  public var thumbnailMaxEdge: Int
  public var heicQuality: Double
  /// Above this many recognised characters, an image is treated as a document: it gets
  /// downsampled but never lossily re-encoded, because lossy compression turns small text
  /// to mush and the whole point of keeping the image is that it is readable.
  public var textHeavyCharacterCount: Int

  public static let `default` = ImageTieringPolicy(
    downscaleAfter: 30 * 24 * 3600,
    thumbnailAfter: 365 * 24 * 3600,
    downscaleMaxEdge: 2048,
    thumbnailMaxEdge: 512,
    heicQuality: 0.7,
    textHeavyCharacterCount: 120
  )

  public init(
    downscaleAfter: TimeInterval,
    thumbnailAfter: TimeInterval,
    downscaleMaxEdge: Int,
    thumbnailMaxEdge: Int,
    heicQuality: Double,
    textHeavyCharacterCount: Int
  ) {
    self.downscaleAfter = downscaleAfter
    self.thumbnailAfter = thumbnailAfter
    self.downscaleMaxEdge = downscaleMaxEdge
    self.thumbnailMaxEdge = thumbnailMaxEdge
    self.heicQuality = heicQuality
    self.textHeavyCharacterCount = textHeavyCharacterCount
  }

  /// The tier a clip of this age belongs in. Pinned clips are exempt entirely.
  public func tier(forAge age: TimeInterval) -> ImageTier {
    if age >= thumbnailAfter { return .thumbnail }
    if age >= downscaleAfter { return .downscaled }
    return .original
  }

  public func maxEdge(for tier: ImageTier) -> Int? {
    switch tier {
    case .original: return nil
    case .downscaled: return downscaleMaxEdge
    case .thumbnail: return thumbnailMaxEdge
    }
  }
}

/// One clip the tiering job intends to touch, and what it expects to save.
public struct ImageTieringPlanItem: Sendable, Equatable {
  public let clipID: Int64
  public let currentTier: ImageTier
  public let targetTier: ImageTier
  public let currentBytes: Int64
  /// Lossless because the image carries a lot of text.
  public let textHeavy: Bool
}

public struct ImageTieringResult: Sendable, Equatable {
  public var clipsProcessed: Int = 0
  public var bytesBefore: Int64 = 0
  public var bytesAfter: Int64 = 0
  public var bytesSaved: Int64 { max(0, bytesBefore - bytesAfter) }

  public init(clipsProcessed: Int = 0, bytesBefore: Int64 = 0, bytesAfter: Int64 = 0) {
    self.clipsProcessed = clipsProcessed
    self.bytesBefore = bytesBefore
    self.bytesAfter = bytesAfter
  }
}

/// Re-encoding, isolated from the database so it can be tested on plain bytes.
public enum ImageReencoder {
  /// Decodes at reduced size rather than decoding full-resolution and then shrinking.
  ///
  /// `CGImageSourceCreateThumbnailAtIndex` with a max pixel size lets ImageIO skip most of
  /// the work; the naive path allocates the full-resolution bitmap first, which for a
  /// Retina screenshot is hundreds of megabytes for an image we are about to throw away.
  public static func downsample(_ data: Data, maxEdge: Int) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [
      kCGImageSourceShouldCache: false
    ] as CFDictionary) else {
      return nil
    }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: false,
      kCGImageSourceThumbnailMaxPixelSize: maxEdge
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }

  /// HEIC rather than AVIF: Apple Silicon encodes HEIC in hardware, and this runs as a
  /// background maintenance task on battery-powered machines.
  public static func encodeHEIC(_ image: CGImage, quality: Double) -> Data? {
    encode(image, type: UTType.heic.identifier, quality: quality)
  }

  /// Lossless, for images whose value is the text in them.
  public static func encodePNG(_ image: CGImage) -> Data? {
    encode(image, type: UTType.png.identifier, quality: 1.0)
  }

  private static func encode(_ image: CGImage, type: String, quality: Double) -> Data? {
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, type as CFString, 1, nil) else {
      return nil
    }
    CGImageDestinationAddImage(destination, image, [
      kCGImageDestinationLossyCompressionQuality: quality
    ] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return output as Data
  }

  public static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int else {
      return nil
    }
    return (width, height)
  }
}

public extension ArchiveStore {
  /// What the tiering job would do, without doing any of it.
  ///
  /// The first run is shown to the user as a preview because the operation cannot be
  /// undone. There is no going back from a 512-pixel thumbnail.
  func planImageTiering(
    policy: ImageTieringPolicy = .default,
    now: Date = Date(),
    limit: Int = 500
  ) throws -> [ImageTieringPlanItem] {
    try queue.read { db in
      var plan: [ImageTieringPlanItem] = []
      try db.queryEach(
        """
        SELECT
          c.id                          AS clip_id,
          c.image_tier                  AS image_tier,
          c.last_copied_at              AS last_copied_at,
          COALESCE(o.char_count, 0)     AS char_count,
          SUM(cc.byte_count)            AS bytes
        FROM clips c
        JOIN clip_contents cc ON cc.clip_id = c.id AND cc.pasteboard_type IN (?, ?, ?, ?)
        LEFT JOIN clip_ocr o ON o.clip_id = c.id
        WHERE c.pinned = 0
        GROUP BY c.id
        ORDER BY c.last_copied_at ASC
        LIMIT ?;
        """,
        [PasteboardType.png, PasteboardType.tiff, PasteboardType.jpeg, PasteboardType.heic, limit]
      ) { row in
        guard let clipID = row.int("clip_id"), let copiedAt = row.date("last_copied_at") else { return }
        let current = ImageTier(rawValue: Int(row.int("image_tier") ?? 0)) ?? .original
        let target = policy.tier(forAge: now.timeIntervalSince(copiedAt))
        guard target.rawValue > current.rawValue else { return }
        plan.append(ImageTieringPlanItem(
          clipID: clipID,
          currentTier: current,
          targetTier: target,
          currentBytes: row.int("bytes") ?? 0,
          textHeavy: Int(row.int("char_count") ?? 0) >= policy.textHeavyCharacterCount
        ))
      }
      return plan
    }
  }

  /// Applies a plan. Batched, and safe to stop between items.
  @discardableResult
  func applyImageTiering(
    _ plan: [ImageTieringPlanItem],
    policy: ImageTieringPolicy = .default,
    shouldContinue: () -> Bool = { true }
  ) throws -> ImageTieringResult {
    var result = ImageTieringResult()

    for item in plan {
      guard shouldContinue() else { break }
      guard let maxEdge = policy.maxEdge(for: item.targetTier) else { continue }

      // Read and re-encode outside the write transaction: encoding is by far the slowest
      // part, and holding the write lock across it would block capture.
      let existing = try contents(of: item.clipID).filter { PasteboardType.images.contains($0.pasteboardType) }
      guard !existing.isEmpty else { continue }

      var replacements: [ClipContent] = []
      var before: Int64 = 0
      var after: Int64 = 0
      for content in existing {
        before += Int64(content.value.count)
        guard let downsampled = ImageReencoder.downsample(content.value, maxEdge: maxEdge) else {
          after += Int64(content.value.count)
          continue
        }
        // Text-heavy images are downsampled but stay lossless.
        let encoded = item.textHeavy
          ? ImageReencoder.encodePNG(downsampled)
          : ImageReencoder.encodeHEIC(downsampled, quality: policy.heicQuality)
        guard let encoded, encoded.count < content.value.count else {
          after += Int64(content.value.count)
          continue
        }
        let newType = item.textHeavy ? PasteboardType.png : PasteboardType.heic
        replacements.append(ClipContent(pasteboardType: newType, value: encoded))
        after += Int64(encoded.count)
      }
      // Even when nothing was worth replacing, the clip is still marked as tiered.
      // Otherwise an image that cannot usefully be re-encoded — already small, or one whose
      // downsampled form compresses worse than the original — would be re-planned,
      // re-decoded and re-encoded on every single maintenance pass, forever.
      guard !replacements.isEmpty else {
        try queue.write { db in
          try db.run(
            "UPDATE clips SET image_tier = ?, tiered_at = ? WHERE id = ?;",
            [item.targetTier.rawValue, Date(), item.clipID]
          )
        }
        result.clipsProcessed += 1
        result.bytesBefore += before
        result.bytesAfter += before
        continue
      }

      try queue.write { db in
        guard let contentKey = try db.scalar("SELECT content_key FROM clips WHERE id = ?;", [item.clipID]).dataValue else {
          return
        }
        for old in existing {
          if let row = try db.queryOne(
            "SELECT storage, value_ref FROM clip_contents WHERE clip_id = ? AND pasteboard_type = ?;",
            [item.clipID, old.pasteboardType]
          ), ContentStorage(rawValue: Int(row.int("storage") ?? 0)) == .blob, let digest = row.data("value_ref") {
            try BlobStore.release(digest, in: db)
          }
          try db.run(
            "DELETE FROM clip_contents WHERE clip_id = ? AND pasteboard_type = ?;",
            [item.clipID, old.pasteboardType]
          )
        }
        for replacement in replacements {
          try writeContent(replacement, clipID: item.clipID, contentKey: contentKey, in: db)
        }
        try db.run(
          "UPDATE clips SET image_tier = ?, tiered_at = ? WHERE id = ?;",
          [item.targetTier.rawValue, Date(), item.clipID]
        )
      }

      result.clipsProcessed += 1
      result.bytesBefore += before
      result.bytesAfter += after
    }

    if result.clipsProcessed > 0 {
      try flushDeletedPages()
      try reclaimSpace()
    }
    return result
  }
}
