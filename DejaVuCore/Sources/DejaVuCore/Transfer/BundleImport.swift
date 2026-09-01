import Foundation

public struct BundleImportResult: Sendable, Equatable {
  public var imported: Int = 0
  public var skipped: Int = 0
  public var failed: Int = 0

  public init(imported: Int = 0, skipped: Int = 0, failed: Int = 0) {
    self.imported = imported
    self.skipped = skipped
    self.failed = failed
  }
}

/// Reads an export bundle back in.
///
/// This is what makes the export a backup rather than a one-way dump, and it costs almost
/// nothing on top of the writer. It also means the export format has to stay honest: if a
/// field cannot be read back, it should not have been written.
public enum BundleImporter {
  public static func manifest(at directory: URL) throws -> ExportManifest {
    let data = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
    return try JSONDecoder().decode(ExportManifest.self, from: data)
  }

  @discardableResult
  public static func `import`(
    from directory: URL,
    into store: ArchiveStore,
    shouldContinue: () -> Bool = { true },
    onProgress: ((Int) -> Void)? = nil
  ) throws -> BundleImportResult {
    let clipsURL = directory.appendingPathComponent("clips.jsonl")
    let blobsDirectory = directory.appendingPathComponent("blobs")
    var result = BundleImportResult()

    let decoder = JSONDecoder()
    let handle = try FileHandle(forReadingFrom: clipsURL)
    defer { try? handle.close() }

    // Read line-wise rather than loading the file: a real bundle is gigabytes.
    for line in LineReader(handle: handle) {
      guard shouldContinue() else { break }
      guard !line.isEmpty else { continue }
      do {
        let clip = try decoder.decode(ExportedClip.self, from: line)
        var contents: [ClipContent] = []
        for content in clip.contents {
          let value: Data?
          switch content.encoding {
          case "utf8": value = content.text.map { Data($0.utf8) }
          case "base64": value = content.base64.flatMap { Data(base64Encoded: $0) }
          case "blob": value = content.blob.flatMap { try? Data(contentsOf: blobsDirectory.appendingPathComponent($0)) }
          default: value = nil
          }
          guard let value else { continue }
          contents.append(ClipContent(pasteboardType: content.type, value: value))
        }
        guard !contents.isEmpty else {
          result.skipped += 1
          continue
        }

        let clipID = try store.insert(NewClip(
          contents: contents,
          sourceAppBundleID: clip.sourceApp,
          title: clip.title,
          firstCopiedAt: Exporter.iso8601.date(from: clip.firstCopiedAt) ?? Date(),
          lastCopiedAt: Exporter.iso8601.date(from: clip.lastCopiedAt) ?? Date(),
          pinned: clip.pinned,
          tier: clip.tier == "hot" ? .hot : .archived,
          ocrText: clip.ocr
        ))
        if clip.copyCount > 1 {
          try store.queue.write { try $0.run("UPDATE clips SET copy_count = ? WHERE id = ?;", [clip.copyCount, clipID]) }
        }
        if let vector = clip.vector {
          let quantized = Quantizer.quantize(vector.values)
          try store.storeVector(ClipVector(
            clipID: clipID, kind: VectorKind(rawValue: vector.kind) ?? .text,
            modelVersion: vector.modelVersion, prefixVersion: vector.prefixVersion,
            dims: vector.dims, int8: quantized.values, scale: quantized.scale,
            offset: quantized.offset, binary: Quantizer.binarize(vector.values)
          ))
          try store.setEmbedState(.embedded, textClass: clip.textClass.flatMap(TextClass.init(rawValue:)), simhash: nil, clipID: clipID)
        }
        result.imported += 1
        onProgress?(result.imported)
      } catch {
        result.failed += 1
      }
    }
    return result
  }
}

/// Yields newline-delimited records from a file handle without reading it all at once.
struct LineReader: Sequence, IteratorProtocol {
  private let handle: FileHandle
  private let chunkSize: Int
  private var buffer = Data()
  private var finished = false

  init(handle: FileHandle, chunkSize: Int = 1 << 16) {
    self.handle = handle
    self.chunkSize = chunkSize
  }

  mutating func next() -> Data? {
    while true {
      if let index = buffer.firstIndex(of: 0x0a) {
        let line = buffer[buffer.startIndex..<index]
        buffer.removeSubrange(buffer.startIndex...index)
        return Data(line)
      }
      guard !finished else {
        guard !buffer.isEmpty else { return nil }
        let remainder = buffer
        buffer.removeAll()
        return remainder
      }
      guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else {
        finished = true
        continue
      }
      buffer.append(chunk)
    }
  }
}
