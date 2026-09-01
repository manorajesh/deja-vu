import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DejaVuCore

private func text(_ string: String) -> ClipContent {
  ClipContent(pasteboardType: PasteboardType.string, value: Data(string.utf8))
}

/// A real PNG, so the tiering tests exercise ImageIO rather than a stub.
func makePNG(width: Int, height: Int, seed: UInt8 = 0) -> Data {
  let colorSpace = CGColorSpaceCreateDeviceRGB()
  let context = CGContext(
    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
    space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
  )!
  // A smooth gradient with some structure: representative of a real screenshot, and
  // unlike block noise it neither compresses to nothing nor grows when downsampled.
  for y in 0..<height {
    for x in stride(from: 0, to: width, by: 2) {
      context.setFillColor(
        red: Double((x &+ Int(seed)) % 256) / 255,
        green: Double(y % 256) / 255,
        blue: Double((x &* y / 64) % 256) / 255,
        alpha: 1
      )
      context.fill(CGRect(x: x, y: y, width: 2, height: 1))
    }
  }
  let image = context.makeImage()!
  let out = NSMutableData()
  let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
  CGImageDestinationAddImage(destination, image, nil)
  _ = CGImageDestinationFinalize(destination)
  return out as Data
}

@Suite("Search")
struct SearchTests {
  @Test("finds clips by body text and by recognised text")
  func findsBodyAndOCR() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let article = try store.insert(NewClip(contents: [text("the migration deadlock happened at startup")], title: "the migration"))
    let screenshot = try store.insert(NewClip(
      contents: [ClipContent(pasteboardType: PasteboardType.png, value: makePNG(width: 32, height: 32))],
      title: "",
      ocrText: "fatal error: migration deadlock"
    ))
    _ = try store.insert(NewClip(contents: [text("unrelated grocery list")]))

    let hits = try store.search("deadlock")
    #expect(Set(hits.map(\.clipID)) == [article, screenshot])
    // A screenshot of an error is found by the text of that error.
    #expect(try store.search("fatal").map(\.clipID) == [screenshot])
  }

  @Test("the last term matches as a prefix, so results narrow while typing")
  func prefixMatching() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let id = try store.insert(NewClip(contents: [text("provisioning profile expired")]))
    #expect(try store.search("provis").map(\.clipID) == [id])
    #expect(try store.search("provisioning prof").map(\.clipID) == [id])
    #expect(try store.search("zzz").isEmpty)
  }

  @Test("FTS5 operators typed by the user are inert rather than syntax errors")
  func hostileQueriesAreSafe() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    _ = try store.insert(NewClip(contents: [text("select * from users where name = \"bob\"")]))

    // Every one of these is an FTS5 operator or syntax error if passed through raw.
    for query in ["\"", "*", "foo(bar", "AND", "NEAR(a b)", "users OR", "-name", "a\"\"b", ""] {
      #expect(throws: Never.self) { _ = try store.search(query) }
    }
    #expect(try store.search("users").count == 1)
    #expect(try store.search("\"bob\"").count == 1)
  }

  @Test("search composes with a date range instead of resetting it")
  func searchWithinDateRange() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let old = Date(timeIntervalSince1970: 1_600_000_000)
    let recent = Date(timeIntervalSince1970: 1_700_000_000)
    _ = try store.insert(NewClip(contents: [text("deploy script")], firstCopiedAt: old, lastCopiedAt: old))
    let newer = try store.insert(NewClip(contents: [text("deploy script")], firstCopiedAt: recent, lastCopiedAt: recent))

    #expect(try store.search("deploy").count == 2)
    let ranged = try store.search("deploy", from: recent.addingTimeInterval(-60), to: recent.addingTimeInterval(60))
    #expect(ranged.map(\.clipID) == [newer])
  }
}

@Suite("Tiering")
struct TieringTests {
  @Test("demotion moves old clips out of the hot window and never touches pins")
  func demotionRespectsHotWindowAndPins() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    var ids: [Int64] = []
    for index in 0..<10 {
      ids.append(try store.insert(NewClip(
        contents: [text("clip \(index)")],
        title: "clip \(index)",
        firstCopiedAt: base.addingTimeInterval(Double(index)),
        lastCopiedAt: base.addingTimeInterval(Double(index)),
        pinned: index == 0
      )))
    }

    let result = try store.demoteToArchive(keepingHot: 3)
    // 10 clips, 3 stay hot, 1 of the remainder is pinned and exempt.
    #expect(result.clipsDemoted == 6)
    #expect(try store.clipCount(tier: .hot) == 4)
    #expect(try store.clip(id: ids[0])?.tier == .hot)
    #expect(try store.clip(id: ids[0])?.pinned == true)
    // The newest three are untouched.
    #expect(try store.clip(id: ids[9])?.tier == .hot)
  }

  @Test("a redundant TIFF is dropped when the same clip already has a PNG")
  func dropsRedundantTIFF() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let png = makePNG(width: 64, height: 64)
    // A TIFF of the same pixels is vastly larger, which is the whole reason to drop it.
    let tiff = Data(repeating: 0xAB, count: png.count * 8)
    let id = try store.insert(NewClip(contents: [
      ClipContent(pasteboardType: PasteboardType.png, value: png),
      ClipContent(pasteboardType: PasteboardType.tiff, value: tiff)
    ]))

    #expect(try Set(store.contentTypes(of: id)) == [PasteboardType.png, PasteboardType.tiff])
    let result = try store.demoteToArchive(keepingHot: 0)
    #expect(result.representationsDropped == 1)
    #expect(result.bytesReclaimed == Int64(tiff.count))
    #expect(try store.contentTypes(of: id) == [PasteboardType.png])
    // The PNG still decodes.
    #expect(try store.content(of: id, type: PasteboardType.png) == png)
  }

  @Test("age decides the image tier")
  func policyThresholds() {
    let policy = ImageTieringPolicy.default
    #expect(policy.tier(forAge: 3600) == .original)
    #expect(policy.tier(forAge: 40 * 24 * 3600) == .downscaled)
    #expect(policy.tier(forAge: 400 * 24 * 3600) == .thumbnail)
    #expect(policy.maxEdge(for: .thumbnail) == 512)
    #expect(policy.maxEdge(for: .original) == nil)
  }

  @Test("downsampling actually reduces the stored pixels")
  func downsampleReducesSize() throws {
    let original = makePNG(width: 1600, height: 900)
    let image = try #require(ImageReencoder.downsample(original, maxEdge: 512))
    #expect(max(image.width, image.height) == 512)
    let heic = try #require(ImageReencoder.encodeHEIC(image, quality: 0.7))
    #expect(heic.count < original.count)
    #expect(ImageReencoder.pixelSize(of: heic)?.width == 512)
  }

  @Test("an old image is re-encoded smaller; a text-heavy one stays lossless")
  func applyTiering() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let ancient = Date().addingTimeInterval(-400 * 24 * 3600)
    let png = makePNG(width: 1200, height: 800)

    let photo = try store.insert(NewClip(
      contents: [ClipContent(pasteboardType: PasteboardType.png, value: png)],
      firstCopiedAt: ancient, lastCopiedAt: ancient
    ))
    let document = try store.insert(NewClip(
      contents: [ClipContent(pasteboardType: PasteboardType.png, value: png)],
      firstCopiedAt: ancient, lastCopiedAt: ancient,
      ocrText: String(repeating: "readable text ", count: 40)
    ))

    let plan = try store.planImageTiering()
    #expect(plan.count == 2)
    #expect(plan.allSatisfy { $0.targetTier == .thumbnail })
    #expect(plan.first { $0.clipID == document }?.textHeavy == true)
    #expect(plan.first { $0.clipID == photo }?.textHeavy == false)

    let result = try store.applyImageTiering(plan)
    #expect(result.clipsProcessed == 2)
    #expect(result.bytesSaved > 0)

    // The photo became a lossy HEIC; the text-heavy one stayed a lossless PNG.
    #expect(try store.contentTypes(of: photo) == [PasteboardType.heic])
    #expect(try store.contentTypes(of: document) == [PasteboardType.png])
    // Both are still decodable images at the thumbnail size.
    let photoBytes = try #require(try store.content(of: photo, type: PasteboardType.heic))
    #expect(ImageReencoder.pixelSize(of: photoBytes)?.width == 512)
    #expect(try store.clip(id: photo)?.imageTier == .thumbnail)

    // Re-planning finds nothing left to do.
    #expect(try store.planImageTiering().isEmpty)
  }

  @Test("pinned clips are never re-encoded")
  func pinnedImagesAreExempt() throws {
    let dir = TempDirectory()
    let store = try ArchiveStore(directory: dir.url, keyStore: InMemoryKeyStore())
    let ancient = Date().addingTimeInterval(-400 * 24 * 3600)
    _ = try store.insert(NewClip(
      contents: [ClipContent(pasteboardType: PasteboardType.png, value: makePNG(width: 800, height: 600))],
      firstCopiedAt: ancient, lastCopiedAt: ancient, pinned: true
    ))
    #expect(try store.planImageTiering().isEmpty)
  }
}
