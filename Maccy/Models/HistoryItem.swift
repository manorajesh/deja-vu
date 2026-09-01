import AppKit
import Defaults
import DejaVuCore
import Observation
import Sauce
import Vision

// Formerly a SwiftData `@Model`. Persistence now lives in DejaVuCore's encrypted archive,
// but the shape of this type is deliberately unchanged: every view, sorter and test that
// touches a `HistoryItem` still sees exactly the same surface.
//
// Three things the `@Model` macro used to provide have to be supplied by hand: observation
// (the `@Observable` below, which the settings views bind to), identity-based equality, and
// lazy loading of `contents`.
@Observable
class HistoryItem: Identifiable, Equatable, Hashable {
  static var supportedPins: Set<String> {
    // "a" reserved for select all
    // "q" reserved for quit
    // "v" reserved for paste
    // "w" reserved for close window
    // "z" reserved for undo/redo
    var keys = Set([
      "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l",
      "m", "n", "o", "p", "r", "s", "t", "u", "x", "y"
    ])

    if let deleteKey = KeyChord.deleteKey,
       let character = Sauce.shared.character(for: Int(deleteKey.QWERTYKeyCode), cocoaModifiers: []) {
      keys.remove(character)
    }

    if let pinKey = KeyChord.pinKey,
       let character = Sauce.shared.character(for: Int(pinKey.QWERTYKeyCode), cocoaModifiers: []) {
      keys.remove(character)
    }
    if let previewKey = KeyChord.previewKey,
       let character = Sauce.shared.character(for: Int(previewKey.QWERTYKeyCode), cocoaModifiers: []) {
      keys.remove(character)
    }

    return keys
  }

  @MainActor
  static var availablePins: [String] {
    availablePins(in: History.shared.all.compactMap {
      if $0.isPinned { return $0.item }
      return nil
    })
  }

  @MainActor
  static func availablePins(in items: [HistoryItem]) -> [String] {
    let assignedPins = Set(items.compactMap(\.pin))
    return Array(supportedPins.subtracting(assignedPins))
  }

  @MainActor
  static var randomAvailablePin: String { availablePins.randomElement() ?? "" }

  private static let transientTypes: [String] = [
    NSPasteboard.PasteboardType.modified.rawValue,
    NSPasteboard.PasteboardType.fromMaccy.rawValue,
    NSPasteboard.PasteboardType.linkPresentationMetadata.rawValue,
    NSPasteboard.PasteboardType.customWebKitPasteboardData.rawValue,
    NSPasteboard.PasteboardType.source.rawValue,
    NSPasteboard.PasteboardType.customChromiumWebData.rawValue,
    NSPasteboard.PasteboardType.chromiumSourceUrl.rawValue,
    NSPasteboard.PasteboardType.chromiumSourceToken.rawValue,
    NSPasteboard.PasteboardType.notesRichText.rawValue
  ]
  private static let imageTypes: [NSPasteboard.PasteboardType] = StorageType.images.types

  var application: String?
  var firstCopiedAt: Date = Date.now
  var lastCopiedAt: Date = Date.now
  var numberOfCopies: Int = 1
  /// Setting this persists straight away.
  ///
  /// Pins are toggled from several places — the decorator, the settings table, a merge in
  /// `History.add` — and routing persistence through the property means none of them can
  /// forget. Upstream got this from SwiftData tracking the mutation.
  var pin: String? {
    didSet {
      guard oldValue != pin, let archiveID else { return }
      Storage.shared.setPin(pin, forClip: archiveID)
    }
  }
  var title = ""

  /// Row id in the archive, or nil for an item that has not been stored yet.
  var archiveID: Int64?

  /// SHA-256 of the plain text only.
  ///
  /// Rich representations differ between applications for identical text — Safari and
  /// Notes produce different HTML for the same sentence — so hashing everything would make
  /// dedupe miss. Kept on the item so that finding a duplicate is a comparison of 32 bytes
  /// rather than a decrypt of every clip in the window.
  var contentHash: Data?

  /// Loaded on demand from the archive.
  ///
  /// SwiftData used to fault these in; without something equivalent, opening the popup
  /// would decrypt every representation of every visible clip — including images — just to
  /// draw a list of titles. The popup renders from `title` alone, so payloads stay
  /// untouched until something actually asks for one.
  var contents: [HistoryItemContent] {
    get {
      if let loadedContents { return loadedContents }
      guard let archiveID else { return [] }
      let fetched = ((try? Storage.shared.archive.contents(of: archiveID)) ?? [])
        .map { HistoryItemContent(type: $0.pasteboardType, value: $0.value) }
      for content in fetched { content.item = self }
      loadedContents = fetched
      return fetched
    }
    set {
      for content in newValue { content.item = self }
      loadedContents = newValue
    }
  }

  // Written from inside `contents`' getter. If these were observed, every read would report
  // a mutation and SwiftUI would re-render itself in a loop.
  @ObservationIgnored private var loadedContents: [HistoryItemContent]?
  @ObservationIgnored private var cachedDecodedImage: NSImage?

  init(contents: [HistoryItemContent] = []) {
    self.contents = contents
    if let data = contents.first(where: { $0.type == NSPasteboard.PasteboardType.string.rawValue })?.value,
       let text = String(data: data, encoding: .utf8), !text.isEmpty {
      contentHash = ContentCipher.digest(Data(text.utf8))
    }
  }

  /// Rebuilds an item from an archive row. Contents stay unloaded.
  init(record: ClipRecord) {
    archiveID = record.id
    application = record.sourceAppBundleID
    firstCopiedAt = record.firstCopiedAt
    lastCopiedAt = record.lastCopiedAt
    numberOfCopies = record.copyCount
    pin = record.pinned ? Storage.shared.pin(forClip: record.id) : nil
    title = record.title
    contentHash = record.contentHash
  }

  /// Drops the decrypted payloads, so a long-lived list does not pin every clip's bytes in
  /// memory. Titles and metadata are unaffected.
  func unloadContents() {
    loadedContents = nil
    clearDecodedImageCache()
  }

  /// Identity, not value: two items with the same text are still two clips.
  /// `@Model` used to synthesise this from its persistent id.
  @ObservationIgnored private let identity = UUID()
  var id: UUID { identity }

  static func == (lhs: HistoryItem, rhs: HistoryItem) -> Bool { lhs === rhs }

  func hash(into hasher: inout Hasher) { hasher.combine(identity) }

  func supersedes(_ item: HistoryItem) -> Bool {
    return item.contents
      .filter { content in
        !Self.transientTypes.contains(content.type)
      }
      .allSatisfy { content in
        contents.contains(where: { $0.type == content.type && $0.value == content.value })
      }
  }

  func generateTitle() -> String {
    guard image == nil else {
      Task {
        self.performTextRecognition()
      }
      return ""
    }

    // 1k characters is trade-off for performance
    var title = previewableText
      .shortened(to: 1_000)
      .removingScalarsUnsafeForTitleLayout()

    if Defaults[.showSpecialSymbols] {
      if let range = title.range(of: "^ +", options: .regularExpression) {
        title = title.replacingOccurrences(of: " ", with: "·", range: range)
      }
      if let range = title.range(of: " +$", options: .regularExpression) {
        title = title.replacingOccurrences(of: " ", with: "·", range: range)
      }
      title = title
        .replacingOccurrences(of: "\n", with: "⏎")
        .replacingOccurrences(of: "\t", with: "⇥")
    } else {
      title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    return title
  }

  var previewableText: String {
    if !fileURLs.isEmpty {
      fileURLs
        .compactMap { $0.absoluteString.removingPercentEncoding }
        .joined(separator: "\n")
    } else if let text = text, !text.isEmpty {
      text
    } else if let rtf = rtf, !rtf.string.isEmpty {
      rtf.string
    } else if let html = html, !html.string.isEmpty {
      html.string
    } else {
      title
    }
  }

  var fileURLs: [URL] {
    guard !universalClipboardText else {
      return []
    }

    return allContentData([.fileURL])
      .compactMap { URL(dataRepresentation: $0, relativeTo: nil, isAbsolute: true) }
  }

  var htmlData: Data? { contentData([.html]) }
  var html: NSAttributedString? {
    guard let data = htmlData else {
      return nil
    }

    return NSAttributedString(html: data, documentAttributes: nil)
  }

  var imageData: Data? {
    var data: Data?
    data = contentData(Self.imageTypes)
    if data == nil, universalClipboardImage, let url = fileURLs.first {
      data = try? Data(contentsOf: url)
    }

    return data
  }

  var image: NSImage? {
    if let img = cachedDecodedImage {
      return img
    }
    guard let data = imageData else {
      return nil
    }

    cachedDecodedImage = NSImage(data: data)
    return cachedDecodedImage
  }

  var rtfData: Data? { contentData([.rtf]) }
  var rtf: NSAttributedString? {
    guard let data = rtfData else {
      return nil
    }

    return NSAttributedString(rtf: data, documentAttributes: nil)
  }

  func clearDecodedImageCache() {
    cachedDecodedImage?.recache()
    cachedDecodedImage = nil
  }

  var text: String? {
    guard let data = contentData([.string]) else {
      return nil
    }

    return String(data: data, encoding: .utf8)
  }

  var modified: Int? {
    guard let data = contentData([.modified]),
          let modified = String(data: data, encoding: .utf8) else {
      return nil
    }

    return Int(modified)
  }

  var fromMaccy: Bool { contentData([.fromMaccy]) != nil }
  var universalClipboard: Bool { contentData([.universalClipboard]) != nil }

  private var universalClipboardImage: Bool { universalClipboard && fileURLs.first?.pathExtension == "jpeg" }
  private var universalClipboardText: Bool {
    universalClipboard && contentData([.html, .tiff, .png, .jpeg, .rtf, .string, .heic]) != nil
  }

  private func contentData(_ types: [NSPasteboard.PasteboardType]) -> Data? {
    let content = contents.first(where: { content in
      return types.contains(NSPasteboard.PasteboardType(content.type))
    })

    return content?.value
  }

  private func allContentData(_ types: [NSPasteboard.PasteboardType]) -> [Data] {
    return contents
      .filter { types.contains(NSPasteboard.PasteboardType($0.type)) }
      .compactMap { $0.value }
  }

  private func performTextRecognition() {
    guard let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
      return
    }

    let requestHandler = VNImageRequestHandler(cgImage: cgImage)
    let request = VNRecognizeTextRequest(completionHandler: recognizeTextHandler)
    request.recognitionLevel = .fast

    do {
      try requestHandler.perform([request])
    } catch {
      print("Unable to perform the request: \(error).")
    }
  }

  private func recognizeTextHandler(request: VNRequest, error: Error?) {
    guard let observations = request.results as? [VNRecognizedTextObservation] else {
      return
    }

    let recognizedStrings = observations.compactMap { observation in
      return observation.topCandidates(1).first?.string
    }

    let recognized = recognizedStrings.joined(separator: "\n")
    self.title = recognized

    // Recognition finishes well after the clip is written, so the text has to be persisted
    // separately rather than riding along with the insert.
    //
    // This is what keeps a screenshot findable. The image itself will be downsampled by the
    // tiering job and eventually reduced to a 512px thumbnail; its recognised text is kept
    // forever at full fidelity, so a two-year-old thumbnail of an error message is still
    // searchable — and still lands next to the text of that error on the map.
    guard !recognized.isEmpty, let archiveID else { return }
    try? Storage.shared.archive.setTitle(recognized, clipID: archiveID)
    try? Storage.shared.archive.setOCRText(recognized, clipID: archiveID)
  }
}
