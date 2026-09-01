import AppKit
import DejaVuCore
import Foundation
import Observation
import SwiftUI

/// State behind the graph window.
///
/// Reads the archive's projection view, which carries position, time and provenance but no
/// content, so panning around never decrypts a payload. A clip's contents are fetched only
/// when its node is selected.
@Observable
@MainActor
final class GraphModel {
  struct Node: Identifiable, Equatable {
    let id: Int64
    let position: CGPoint
    let timestamp: Date
    let title: String
    let app: String?
    let hasImage: Bool
  }

  struct SelectedClip: Equatable {
    let id: Int64
    let title: String
    let text: String?
    let image: NSImage?
    let app: String?
    let timestamp: Date
    let copyCount: Int
  }

  /// Above this the canvas stops being readable long before it stops being fast, so the
  /// window shows the most recent slice rather than everything.
  static let visibleNodeCap = 6_000

  private(set) var nodes: [Node] = []
  private(set) var worldBounds: CGRect = CGRect(x: -1, y: -1, width: 2, height: 2)
  private(set) var fullDateRange: ClosedRange<Date>?
  private(set) var isLoading = false
  private(set) var status: String = ""
  private(set) var totalClips = 0
  private(set) var positionedClips = 0

  /// The date slider, expressed as two fractions of the archive's full span.
  var rangeStart: Double = 0 {
    didSet { if rangeStart > rangeEnd { rangeStart = rangeEnd } }
  }
  var rangeEnd: Double = 1 {
    didSet { if rangeEnd < rangeStart { rangeEnd = rangeStart } }
  }

  /// Matches are highlighted, never filtered. Removing non-matches would take away the
  /// spatial context that is the only reason to look at a map instead of a list.
  var searchQuery: String = "" {
    didSet { scheduleSearch() }
  }
  private(set) var matchedIDs: Set<Int64> = []
  /// Where the query itself lands, so the user sees *where* they are looking rather than
  /// only what came back.
  private(set) var queryPosition: CGPoint?

  var selectedID: Int64? {
    didSet { loadSelection() }
  }
  private(set) var selected: SelectedClip?

  var zoom: Double = 1
  var pan: CGSize = .zero

  private var searchTask: Task<Void, Never>?
  private let store: ArchiveStore
  private let embedder: any TextEmbedder

  init(store: ArchiveStore = Storage.shared.archive, embedder: any TextEmbedder = HashingEmbedder()) {
    self.store = store
    self.embedder = embedder
  }

  var visibleDateRange: ClosedRange<Date>? {
    guard let full = fullDateRange else { return nil }
    let span = full.upperBound.timeIntervalSince(full.lowerBound)
    guard span > 0 else { return full }
    let lower = full.lowerBound.addingTimeInterval(span * rangeStart)
    let upper = full.lowerBound.addingTimeInterval(span * rangeEnd)
    return lower...max(lower, upper)
  }

  func load() {
    isLoading = true
    defer { isLoading = false }
    do {
      fullDateRange = try store.dateRange()
      totalClips = try store.clipCount()
      let projections = try store.projections(
        from: visibleDateRange?.lowerBound,
        to: visibleDateRange?.upperBound,
        limit: Self.visibleNodeCap
      )
      positionedClips = projections.count
      nodes = projections.map {
        Node(
          id: $0.clipID,
          position: CGPoint(x: $0.x, y: $0.y),
          timestamp: $0.timestamp,
          title: $0.title,
          app: $0.sourceAppBundleID,
          hasImage: $0.hasImage
        )
      }
      recomputeBounds()
      status = statusLine()
    } catch {
      status = "Could not read the archive: \(error)"
    }
  }

  private func statusLine() -> String {
    if totalClips == 0 {
      return "Nothing archived yet. Copy something."
    }
    if positionedClips == 0 {
      return "\(totalClips) clips archived, none positioned yet — the layout runs in the background."
    }
    return "\(positionedClips) of \(totalClips) clips shown"
  }

  private func recomputeBounds() {
    guard !nodes.isEmpty else {
      worldBounds = CGRect(x: -1, y: -1, width: 2, height: 2)
      return
    }
    let xs = nodes.map(\.position.x)
    let ys = nodes.map(\.position.y)
    let minX = xs.min()!, maxX = xs.max()!
    let minY = ys.min()!, maxY = ys.max()!
    // A degenerate box (every node coincident) would divide by zero when fitting.
    let width = max(maxX - minX, 1)
    let height = max(maxY - minY, 1)
    worldBounds = CGRect(x: minX, y: minY, width: width, height: height).insetBy(dx: -width * 0.05, dy: -height * 0.05)
  }

  // MARK: - Search

  private func scheduleSearch() {
    searchTask?.cancel()
    let query = searchQuery
    guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
      matchedIDs = []
      queryPosition = nil
      return
    }
    searchTask = Task { [weak self] in
      // Debounced: the archive is large and every keystroke would otherwise start a scan.
      try? await Task.sleep(for: .milliseconds(180))
      guard !Task.isCancelled else { return }
      await self?.runSearch(query)
    }
  }

  /// Hybrid: exact lexical matches unioned with semantic neighbours.
  ///
  /// The popup deliberately stays lexical and keyboard-first, exactly as upstream wrote it.
  /// This is the other surface, where "what was that thing about certificates" should work.
  /// Both share one FTS5 index — a second query mixer, not second infrastructure.
  private func runSearch(_ query: String) {
    var matches = Set<Int64>()
    if let lexical = try? store.search(query, limit: 300) {
      matches.formUnion(lexical.map(\.clipID))
    }

    var marker: CGPoint?
    if let queryVector = try? embedder.embedQuery(query),
       !queryVector.isEmpty,
       let codes = try? store.binaryCodes(kind: .text),
       !codes.isEmpty,
       let vectors = try? store.allVectors(kind: .text) {
      let matrix = VectorMatrix(vectors: vectors)
      let neighbours = KNN.search(query: queryVector, binaryCodes: codes, matrix: matrix, limit: 60)

      // The floor decides what counts as a *match* worth highlighting...
      matches.formUnion(neighbours.filter { $0.similarity >= KNN.defaultSimilarityFloor }.map(\.id))

      // ...but the marker is placed from the nearest neighbours whatever their similarity.
      // A query that matches nothing strongly still lands somewhere, and showing the user
      // that it landed in an empty region is exactly the information they need. Suppressing
      // the marker in that case hides the most useful answer the view can give.
      let positions = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, LayoutPoint(x: $0.position.x, y: $0.position.y)) })
      let anchors = Array(neighbours.prefix(8)).filter { $0.similarity > 0 }
      if !anchors.isEmpty {
        let placed = LayoutOptimizer.placeNewPoint(
          neighbours: anchors, existing: positions, seed: UInt64(truncatingIfNeeded: query.hashValue), jitter: 0
        )
        marker = CGPoint(x: placed.x, y: placed.y)
      }
    }

    matchedIDs = matches
    queryPosition = marker
  }

  // MARK: - Selection

  private func loadSelection() {
    guard let selectedID, let node = nodes.first(where: { $0.id == selectedID }) else {
      selected = nil
      return
    }
    let record = try? store.clip(id: selectedID)
    let contents = (try? store.contents(of: selectedID)) ?? []
    let text = contents.first { $0.pasteboardType == PasteboardType.string }
      .flatMap { String(data: $0.value, encoding: .utf8) }
    let image = contents.first { PasteboardType.images.contains($0.pasteboardType) }
      .flatMap { NSImage(data: $0.value) }

    selected = SelectedClip(
      id: selectedID,
      title: node.title.isEmpty ? (text?.shortened(to: 80) ?? "Untitled") : node.title,
      text: text,
      image: image,
      app: node.app,
      timestamp: node.timestamp,
      copyCount: record?.copyCount ?? 1
    )
  }

  func copySelectionToPasteboard() {
    guard let selectedID, let contents = try? store.contents(of: selectedID) else { return }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    for content in contents {
      pasteboard.setData(content.value, forType: NSPasteboard.PasteboardType(content.pasteboardType))
    }
  }

  /// A stable colour per source application, so a cluster's provenance is readable at a
  /// glance without a legend.
  static func hue(for app: String?) -> Double {
    guard let app, !app.isEmpty else { return 0.0 }
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in app.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x1000_0000_01b3
    }
    return Double(hash % 360) / 360.0
  }
}
