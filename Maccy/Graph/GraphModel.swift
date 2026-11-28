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
///
/// Every archive read and every vector comparison happens off the main actor. The window
/// must stay at frame rate while the archive is large and the search box is busy; the main
/// actor only ever receives finished results.
@Observable
@MainActor
final class GraphModel {
  enum Mode: String, CaseIterable, Identifiable {
    /// Position comes from what a clip says: the embedding layout.
    case meaning
    /// Position comes from when it was copied: sessions along a spiral, newest at the centre.
    case time

    var id: Self { self }
  }

  struct Node: Identifiable, Equatable {
    let id: Int64
    /// Where the node sits in the current mode.
    var position: CGPoint
    let meaningPosition: CGPoint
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
    let firstCopied: Date
    let copyCount: Int
    let isHot: Bool
  }

  /// Above this the canvas stops being readable long before it stops being fast, so the
  /// window shows the most recent slice rather than everything.
  static let visibleNodeCap = 8_000
  static let histogramBuckets = 72

  // MARK: Data

  private(set) var nodes: [Node] = []
  private(set) var worldBounds: CGRect = CGRect(x: -1, y: -1, width: 2, height: 2)
  private(set) var fullDateRange: ClosedRange<Date>?
  private(set) var histogram: [Int] = []
  /// The links drawn between clips — each clip to its few nearest in meaning, or to the
  /// clips copied around it when it has no meaning to compare — as pairs of node indices.
  private(set) var links: [(Int, Int)] = []
  /// For each node index, the indices it is linked to.
  private(set) var adjacency: [[Int]] = []
  private(set) var isLoading = false
  private(set) var hasLoaded = false
  private(set) var status: String = ""
  private(set) var totalClips = 0
  private(set) var positionedClips = 0
  private(set) var settlingClips = 0

  var mode: Mode = .meaning {
    didSet {
      guard mode != oldValue else { return }
      applyMode(animated: true)
    }
  }

  /// The date range, as two fractions of the archive's full span.
  var rangeStart: Double = 0 {
    didSet { if rangeStart > rangeEnd { rangeStart = rangeEnd } }
  }
  var rangeEnd: Double = 1 {
    didSet { if rangeEnd < rangeStart { rangeEnd = rangeStart } }
  }

  // MARK: Search

  /// Matches are highlighted, never filtered. Removing non-matches would take away the
  /// spatial context that is the only reason to look at a map instead of a list.
  var searchQuery: String = "" {
    didSet {
      guard searchQuery != oldValue else { return }
      scheduleSearch()
    }
  }
  private(set) var matchedIDs: Set<Int64> = []
  private(set) var isSearching = false
  /// Where the query itself lands, so the user sees *where* they are looking rather than
  /// only what came back.
  private(set) var queryPosition: CGPoint?
  private var queryMeaningPosition: CGPoint?

  // MARK: Selection

  var selectedID: Int64? {
    didSet {
      guard selectedID != oldValue else { return }
      loadSelection()
    }
  }
  private(set) var selected: SelectedClip?
  /// The selected clip's nearest neighbours, drawn as faint constellation lines.
  private(set) var neighbourIDs: [Int64] = []
  var hoveredID: Int64?

  // MARK: Viewport

  /// World coordinate at the centre of the view, and a zoom relative to fitting the map.
  var center: CGPoint = .zero
  var zoom: CGFloat = 1
  var viewSize: CGSize = CGSize(width: 900, height: 600)

  // MARK: Animation

  /// Tweens run only while something is moving; the canvas's timeline is paused otherwise.
  private(set) var isAnimating = false
  private var tween: Tween?

  private struct Tween {
    let start: Date
    let duration: TimeInterval
    let fromPositions: [CGPoint]?
    let toPositions: [CGPoint]?
    let fromCenter: CGPoint
    let toCenter: CGPoint
    let fromZoom: CGFloat
    let toZoom: CGFloat
  }

  private var searchTask: Task<Void, Never>?
  private var loadTask: Task<Void, Never>?
  private var selectionTask: Task<Void, Never>?
  private var layoutObserver: NSObjectProtocol?
  private let store: ArchiveStore
  private let embedder: any TextEmbedder
  private var timePositions: [Int64: CGPoint] = [:]
  /// Dates placed along the Time spiral.
  private(set) var timeLandmarks: [(position: CGPoint, label: String)] = []

  init(store: ArchiveStore = Storage.shared.archive, embedder: any TextEmbedder = Embedders.text) {
    self.store = store
    self.embedder = embedder
  }

  /// Reloads when the background pipeline places new clips or relays the map out.
  func observeArchive() {
    guard layoutObserver == nil else { return }
    layoutObserver = NotificationCenter.default.addObserver(
      forName: .archiveLayoutChanged, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.load(keepViewport: true) }
    }
  }

  var visibleDateRange: ClosedRange<Date>? {
    guard let full = fullDateRange else { return nil }
    let span = full.upperBound.timeIntervalSince(full.lowerBound)
    guard span > 0 else { return full }
    let lower = full.lowerBound.addingTimeInterval(span * rangeStart)
    let upper = full.lowerBound.addingTimeInterval(span * rangeEnd)
    return lower...max(lower, upper)
  }

  var isRangeLimited: Bool { rangeStart > 0.0001 || rangeEnd < 0.9999 }

  // MARK: - Loading

  private struct Snapshot: Sendable {
    var fullRange: ClosedRange<Date>?
    var total = 0
    var pending = 0
    var projections: [ClipProjection] = []
    var timeline: [(clipID: Int64, timestamp: Date, app: String?)] = []
    var histogram: [Int] = []
  }

  /// Starts a reload; the result lands on the main actor when it is ready.
  func load(keepViewport: Bool = false) {
    loadTask?.cancel()
    loadTask = Task { await reload(keepViewport: keepViewport) }
  }

  /// Reloads and waits for it. The window uses `load()`; tests await this.
  func reload(keepViewport: Bool = false) async {
    isLoading = true
    defer { isLoading = false }
    let store = store
    let start = rangeStart
    let end = rangeEnd
    let previousRange = fullDateRange

    let snapshot = await Task.detached(priority: .userInitiated) { () -> Snapshot? in
      do {
        var snapshot = Snapshot()
        snapshot.fullRange = try store.dateRange()
        snapshot.total = try store.clipCount()
        snapshot.pending = try store.pendingEmbeddingCount()
        // Keep the slider's fractions meaning the same dates if the archive grew meanwhile.
        let full = snapshot.fullRange ?? previousRange
        var from: Date?
        var to: Date?
        if let full, start > 0 || end < 1 {
          let span = full.upperBound.timeIntervalSince(full.lowerBound)
          from = full.lowerBound.addingTimeInterval(span * start)
          to = full.lowerBound.addingTimeInterval(span * end)
        }
        snapshot.projections = try store.projections(from: from, to: to, limit: GraphModel.visibleNodeCap)
        // Display-only: open clusters into discs of distinct points. The stored layout is
        // untouched, so this never fights the background relayout.
        let separated = LayoutSeparation.separate(snapshot.projections.map { LayoutPoint(x: $0.x, y: $0.y) })
        for index in snapshot.projections.indices {
          snapshot.projections[index].x = separated[index].x
          snapshot.projections[index].y = separated[index].y
        }
        snapshot.timeline = try store.timeline()
        if let full = snapshot.fullRange {
          snapshot.histogram = GraphModel.histogram(of: snapshot.timeline.map(\.timestamp), over: full)
        }
        return snapshot
      } catch {
        return nil
      }
    }.value

    guard !Task.isCancelled else { return }
    guard let snapshot else {
      status = String(localized: "GraphStatusUnreadable")
      return
    }

    fullDateRange = snapshot.fullRange
    totalClips = snapshot.total
    settlingClips = snapshot.pending
    histogram = snapshot.histogram
    positionedClips = snapshot.projections.count

    let previousPositions = Dictionary(nodes.map { ($0.id, $0.position) }, uniquingKeysWith: { lhs, _ in lhs })
    nodes = snapshot.projections.map { projection in
      let meaning = CGPoint(x: projection.x, y: projection.y)
      return Node(
        id: projection.clipID,
        position: meaning,
        meaningPosition: meaning,
        timestamp: projection.timestamp,
        title: projection.title,
        app: projection.sourceAppBundleID,
        hasImage: projection.hasImage
      )
    }
    // Keep the links already known while fresh ones are computed, so a reload never
    // flickers them away; then compute them without holding up the map.
    applyLinks(linkIDs)
    loadLinks()
    timePositions = Self.spiralLayout(of: nodes)
    timeLandmarks = Self.landmarks(for: nodes, positions: timePositions)
    status = statusLine()

    let wasEmpty = !hasLoaded || previousPositions.isEmpty
    applyMode(animated: false)
    // A background relayout moves nodes; let them glide there rather than jump.
    if keepViewport, !wasEmpty {
      let from = nodes.map { previousPositions[$0.id] ?? $0.position }
      if from != nodes.map(\.position) {
        startTween(positions: (from, nodes.map(\.position)), duration: 0.6)
      }
    }
    if !keepViewport || wasEmpty {
      fit(animated: false)
    }
    hasLoaded = true

    if let selectedID, !nodes.contains(where: { $0.id == selectedID }) {
      self.selectedID = nil
    }
    if !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
      scheduleSearch(debounce: false)
    }
  }

  /// Links by clip ID, as last computed; re-indexed whenever the node list changes.
  private var linkIDs: [(Int64, Int64)] = []
  private var linksTask: Task<Void, Never>?

  /// Computes the links in the background — the same edges the layout is built from,
  /// thinned to a few per clip so the picture stays legible. A few seconds for a large
  /// archive, which is why the map does not wait for it.
  private func loadLinks() {
    linksTask?.cancel()
    let store = store
    let floor = embedder.similarityFloor
    let shown = Set(nodes.map(\.id))
    linksTask = Task { [weak self] in
      let ids = await Task.detached(priority: .utility) { () -> [(Int64, Int64)]? in
        #if DEBUG
        let started = CFAbsoluteTimeGetCurrent()
        defer { FrameStats.note(String(format: "links nodes=%d %.0fms", shown.count, (CFAbsoluteTimeGetCurrent() - started) * 1_000)) }
        #endif
        guard let edges = try? GraphBuilder(store: store, k: 4, similarityFloor: floor).graph().edges else { return nil }
        return edges.compactMap { edge in
          shown.contains(edge.source) && shown.contains(edge.target) ? (edge.source, edge.target) : nil
        }
      }.value
      guard !Task.isCancelled, let self, let ids else { return }
      self.linkIDs = ids
      self.applyLinks(ids)
    }
  }

  private func applyLinks(_ ids: [(Int64, Int64)]) {
    let index = Dictionary(nodes.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { lhs, _ in lhs })
    let pairs = ids.compactMap { source, target -> (Int, Int)? in
      guard let a = index[source], let b = index[target], a != b else { return nil }
      return (a, b)
    }
    var adjacency = [[Int]](repeating: [], count: nodes.count)
    for (a, b) in pairs {
      adjacency[a].append(b)
      adjacency[b].append(a)
    }
    links = pairs
    self.adjacency = adjacency
  }

  /// Waits for the links to finish loading. For tests.
  func linksLoaded() async {
    await linksTask?.value
  }

  private func statusLine() -> String {
    if totalClips == 0 {
      return String(localized: "GraphStatusEmpty")
    }
    if positionedClips == 0 {
      return String(format: String(localized: "GraphStatusSettlingAll"), totalClips)
    }
    var line = String(format: String(localized: "GraphStatusCount"), positionedClips, totalClips)
    if settlingClips > 0 {
      line += " · " + String(format: String(localized: "GraphStatusSettling"), settlingClips)
    }
    return line
  }

  nonisolated static func histogram(of dates: [Date], over range: ClosedRange<Date>) -> [Int] {
    var buckets = [Int](repeating: 0, count: histogramBuckets)
    let span = range.upperBound.timeIntervalSince(range.lowerBound)
    guard span > 0 else {
      buckets[histogramBuckets - 1] = dates.count
      return buckets
    }
    for date in dates {
      let fraction = date.timeIntervalSince(range.lowerBound) / span
      let index = min(max(Int(fraction * Double(histogramBuckets)), 0), histogramBuckets - 1)
      buckets[index] += 1
    }
    return buckets
  }


  // MARK: - Modes

  /// Lays out sessions along an Archimedean spiral, newest at the centre.
  ///
  /// A spiral keeps neighbours in time next to each other on screen — which a sunflower or a
  /// force layout would not — while still packing a long history into a square window.
  /// Each session (copies less than a few minutes apart) is a small tight cluster on the
  /// arm, so "what was I doing around then" is a single glance.
  static func spiralLayout(of nodes: [Node]) -> [Int64: CGPoint] {
    guard !nodes.isEmpty else { return [:] }
    let ordered = nodes.sorted { $0.timestamp > $1.timestamp }

    var sessions: [[Node]] = []
    for node in ordered {
      if let last = sessions.last?.last,
         last.timestamp.timeIntervalSince(node.timestamp) <= SessionGraph.defaultGap {
        sessions[sessions.count - 1].append(node)
      } else {
        sessions.append([node])
      }
    }

    var positions: [Int64: CGPoint] = [:]
    let spacing = 1.0            // distance between spiral arms
    var theta = 0.0
    let golden = Double.pi * (3 - 5.0.squareRoot())
    for session in sessions {
      let clusterRadius = 0.18 * Double(session.count).squareRoot()
      // Step along the arm by roughly the cluster's own size, so big sessions get room.
      let radius = spacing * theta / (2 * .pi)
      let arc = max(0.55, clusterRadius * 2 + 0.25)
      theta += arc / max(radius, 0.6)
      let r = spacing * theta / (2 * .pi)
      let centre = CGPoint(x: r * cos(theta), y: r * sin(theta))
      for (index, node) in session.enumerated() {
        // Phyllotaxis inside the cluster: even packing with no grid artefacts.
        let rho = 0.16 * Double(index).squareRoot()
        let phi = Double(index) * golden
        positions[node.id] = CGPoint(x: centre.x + rho * cos(phi), y: centre.y + rho * sin(phi))
      }
    }
    return positions
  }

  /// One label per month (or per day, for a short range), at the newest clip of that
  /// period, thinned so labels never crowd each other.
  static func landmarks(for nodes: [Node], positions: [Int64: CGPoint]) -> [(position: CGPoint, label: String)] {
    guard let newest = nodes.map(\.timestamp).max(), let oldest = nodes.map(\.timestamp).min() else { return [] }
    let byDay = newest.timeIntervalSince(oldest) < 45 * 86_400
    let calendar = Calendar.current
    var seen = Set<DateComponents>()
    var result: [(CGPoint, String)] = []
    for node in nodes.sorted(by: { $0.timestamp > $1.timestamp }) {
      let key = calendar.dateComponents(byDay ? [.year, .month, .day] : [.year, .month], from: node.timestamp)
      guard seen.insert(key).inserted, let position = positions[node.id] else { continue }
      guard !result.contains(where: { hypot($0.0.x - position.x, $0.0.y - position.y) < 0.9 }) else { continue }
      let label = byDay
        ? node.timestamp.formatted(.dateTime.month(.abbreviated).day())
        : node.timestamp.formatted(.dateTime.month(.wide))
      result.append((position, label))
    }
    return result
  }

  private func applyMode(animated: Bool) {
    let from = nodes.map(\.position)
    for index in nodes.indices {
      switch mode {
      case .meaning: nodes[index].position = nodes[index].meaningPosition
      case .time: nodes[index].position = timePositions[nodes[index].id] ?? nodes[index].meaningPosition
      }
    }
    queryPosition = mode == .meaning ? queryMeaningPosition : nil
    let oldBounds = worldBounds
    recomputeBounds()
    if animated {
      let targetCenter = CGPoint(x: worldBounds.midX, y: worldBounds.midY)
      startTween(
        positions: (from, nodes.map(\.position)),
        center: (center, targetCenter), zoom: (zoom, 1),
        duration: 0.7
      )
    } else if oldBounds != worldBounds, !hasLoaded {
      fit(animated: false)
    }
  }

  private func recomputeBounds() {
    guard !nodes.isEmpty else {
      worldBounds = CGRect(x: -1, y: -1, width: 2, height: 2)
      return
    }
    var minX = Double.infinity, maxX = -Double.infinity
    var minY = Double.infinity, maxY = -Double.infinity
    for node in nodes {
      minX = min(minX, node.position.x); maxX = max(maxX, node.position.x)
      minY = min(minY, node.position.y); maxY = max(maxY, node.position.y)
    }
    // A degenerate box (one node, or every node coincident) would divide by zero.
    let width = max(maxX - minX, 2)
    let height = max(maxY - minY, 2)
    worldBounds = CGRect(x: (minX + maxX) / 2 - width / 2, y: (minY + maxY) / 2 - height / 2,
                         width: width, height: height)
      .insetBy(dx: -width * 0.08, dy: -height * 0.08)
  }

  // MARK: - Viewport

  /// The part of the plate labels may be drawn in: all of it, less a margin. The controls
  /// live in the toolbar, the inspector and the bottom bar, never over the map.
  var unobstructedRect: CGRect {
    CGRect(origin: .zero, size: viewSize).insetBy(dx: 8, dy: 8)
  }

  /// Screen points per world unit at zoom 1: the whole map fitted to the view.
  var baseScale: CGFloat {
    let usable = CGSize(width: max(viewSize.width - 64, 100), height: max(viewSize.height - 64, 100))
    return min(usable.width / worldBounds.width, usable.height / worldBounds.height)
  }

  var scale: CGFloat { baseScale * zoom }

  private var screenCentre: CGPoint {
    CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)
  }

  func toScreen(_ world: CGPoint) -> CGPoint {
    let scale = scale
    return CGPoint(
      x: (world.x - center.x) * scale + screenCentre.x,
      // World y grows upward; the screen's grows downward.
      y: -(world.y - center.y) * scale + screenCentre.y
    )
  }

  func toWorld(_ screen: CGPoint) -> CGPoint {
    let scale = scale
    return CGPoint(
      x: (screen.x - screenCentre.x) / scale + center.x,
      y: -(screen.y - screenCentre.y) / scale + center.y
    )
  }

  func pan(by delta: CGSize) {
    cancelViewportTween()
    let scale = scale
    center.x -= delta.width / scale
    center.y += delta.height / scale
  }

  /// Zooms by `factor`, keeping the world point under `anchor` exactly where it is.
  func zoom(by factor: CGFloat, at anchor: CGPoint) {
    cancelViewportTween()
    let before = toWorld(anchor)
    zoom = min(max(zoom * factor, 0.35), 60)
    let after = toWorld(anchor)
    center.x += before.x - after.x
    center.y += before.y - after.y
  }

  func zoomStep(_ factor: CGFloat) {
    let target = min(max(zoom * factor, 0.35), 60)
    startTween(center: (center, center), zoom: (zoom, target), duration: 0.25)
  }

  func fit(animated: Bool = true) {
    let target = CGPoint(x: worldBounds.midX, y: worldBounds.midY)
    if animated {
      startTween(center: (center, target), zoom: (zoom, 1), duration: 0.45)
    } else {
      center = target
      zoom = 1
    }
  }

  /// Glides to a node, zooming in enough to see its neighbourhood.
  func focus(on id: Int64) {
    guard let node = nodes.first(where: { $0.id == id }) else { return }
    startTween(center: (center, node.position), zoom: (zoom, max(zoom, 3.5)), duration: 0.5)
  }

  func node(near screen: CGPoint, within radius: CGFloat = 14) -> Node? {
    var best: (node: Node, distance: CGFloat)?
    let scale = scale
    for node in nodes {
      let x = (node.position.x - center.x) * scale + screenCentre.x
      let y = -(node.position.y - center.y) * scale + screenCentre.y
      let distance = hypot(x - screen.x, y - screen.y)
      guard distance < radius else { continue }
      if best == nil || distance < best!.distance { best = (node, distance) }
    }
    return best?.node
  }

  // MARK: - Animation

  private func startTween(
    positions: ([CGPoint], [CGPoint])? = nil,
    center centerPair: (CGPoint, CGPoint)? = nil,
    zoom zoomPair: (CGFloat, CGFloat)? = nil,
    duration: TimeInterval
  ) {
    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      if let positions { apply(positions: positions.1) }
      if let centerPair { center = centerPair.1 }
      if let zoomPair { zoom = zoomPair.1 }
      return
    }
    tween = Tween(
      start: Date(),
      duration: duration,
      fromPositions: positions?.0,
      toPositions: positions?.1,
      fromCenter: centerPair?.0 ?? center,
      toCenter: centerPair?.1 ?? center,
      fromZoom: zoomPair?.0 ?? zoom,
      toZoom: zoomPair?.1 ?? zoom
    )
    if let positions { apply(positions: positions.0) }
    isAnimating = true
  }

  private func cancelViewportTween() {
    guard let tween, tween.fromPositions == nil else { return }
    self.tween = nil
    isAnimating = false
  }

  private func apply(positions: [CGPoint]) {
    guard positions.count == nodes.count else { return }
    for index in nodes.indices { nodes[index].position = positions[index] }
  }

  /// Advances any running tween to `now`. Called by the canvas on each animation frame.
  func step(to now: Date) {
    guard let tween else { return }
    let t = min(max(now.timeIntervalSince(tween.start) / tween.duration, 0), 1)
    // Ease in-out: things should leave gently and arrive gently.
    let eased = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    if let from = tween.fromPositions, let to = tween.toPositions, from.count == nodes.count, to.count == nodes.count {
      for index in nodes.indices {
        nodes[index].position = CGPoint(
          x: from[index].x + (to[index].x - from[index].x) * eased,
          y: from[index].y + (to[index].y - from[index].y) * eased
        )
      }
    }
    center = CGPoint(
      x: tween.fromCenter.x + (tween.toCenter.x - tween.fromCenter.x) * eased,
      y: tween.fromCenter.y + (tween.toCenter.y - tween.fromCenter.y) * eased
    )
    // Interpolate zoom geometrically, so zooming far does not rush the start.
    zoom = tween.fromZoom * pow(tween.toZoom / tween.fromZoom, eased)
    if t >= 1 {
      self.tween = nil
      isAnimating = false
    }
  }

  // MARK: - Search

  private func scheduleSearch(debounce: Bool = true) {
    searchTask?.cancel()
    let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else {
      matchedIDs = []
      queryPosition = nil
      queryMeaningPosition = nil
      isSearching = false
      return
    }
    isSearching = true
    let store = store
    let embedder = embedder
    let positions = Dictionary(nodes.map { ($0.id, LayoutPoint(x: $0.meaningPosition.x, y: $0.meaningPosition.y)) },
                               uniquingKeysWith: { lhs, _ in lhs })
    searchTask = Task { [weak self] in
      if debounce {
        // Debounced: every keystroke would otherwise start a scan of the archive.
        try? await Task.sleep(for: .milliseconds(160))
      }
      guard !Task.isCancelled else { return }
      let result = await Task.detached(priority: .userInitiated) {
        GraphModel.search(query, store: store, embedder: embedder, positions: positions)
      }.value
      guard !Task.isCancelled, let self else { return }
      self.matchedIDs = result.matches
      self.queryMeaningPosition = result.marker
      self.queryPosition = self.mode == .meaning ? result.marker : nil
      self.isSearching = false
    }
  }

  /// Hybrid: exact lexical matches unioned with semantic neighbours.
  ///
  /// The popup deliberately stays lexical and keyboard-first, exactly as upstream wrote it.
  /// This is the other surface, where "what was that thing about certificates" should work.
  nonisolated static func search(
    _ query: String,
    store: ArchiveStore,
    embedder: any TextEmbedder,
    positions: [Int64: LayoutPoint]
  ) -> (matches: Set<Int64>, marker: CGPoint?) {
    // Lexical first. Measured against Apple's sentence model, exact words are by far the
    // more reliable signal for the short, technical queries people type here ("ssl error",
    // "kubectl"): the model clusters whole clips well but ranks a three-word query against
    // them noisily, with a few generic sentences scoring high against almost anything.
    let lexical = (try? store.search(query, limit: 400)) ?? []
    var matches = Set(lexical.map(\.clipID))

    var semantic: [Neighbour] = []
    if let queryVector = try? embedder.embedQuery(query),
       !queryVector.isEmpty,
       let codes = try? store.binaryCodes(kind: .text),
       !codes.isEmpty,
       let vectors = try? store.allVectors(kind: .text) {
      let matrix = VectorMatrix(vectors: vectors)
      semantic = KNN.search(query: queryVector, binaryCodes: codes, matrix: matrix, limit: 60)
      let best = semantic.first?.similarity ?? 0
      if lexical.isEmpty {
        // Nothing contains the words: meaning is all there is, so take the clips close to
        // the best answer — relative, so a vague query does not light up half the map.
        let floor = max(embedder.similarityFloor + 0.08, best - 0.1)
        matches.formUnion(semantic.prefix(24).filter { $0.similarity >= floor }.map(\.id))
      } else {
        // Words matched: add only clips that are unmistakably about the same thing.
        let floor = max(0.55, best - 0.06)
        matches.formUnion(semantic.prefix(12).filter { $0.similarity >= floor }.map(\.id))
      }
    }

    // Where the query lands: among its best lexical hits when there are any, otherwise
    // among its nearest neighbours whatever their similarity. A query that lands in an
    // empty region is itself the answer "you have nothing like this".
    var anchors: [Neighbour] = lexical.prefix(8).enumerated().map { index, hit in
      Neighbour(id: hit.clipID, similarity: 1 / Float(index + 1))
    }
    if anchors.isEmpty {
      anchors = Array(semantic.prefix(8)).filter { $0.similarity > 0 }
    }
    var marker: CGPoint?
    if anchors.contains(where: { positions[$0.id] != nil }) {
      let placed = LayoutOptimizer.placeNewPoint(
        neighbours: anchors, existing: positions,
        seed: UInt64(truncatingIfNeeded: query.hashValue), jitter: 0
      )
      marker = CGPoint(x: placed.x, y: placed.y)
    }
    return (matches, marker)
  }

  // MARK: - Selection

  private func loadSelection() {
    selectionTask?.cancel()
    guard let selectedID, let node = nodes.first(where: { $0.id == selectedID }) else {
      selected = nil
      neighbourIDs = []
      return
    }
    let store = store
    selectionTask = Task { [weak self] in
      let loaded = await Task.detached(priority: .userInitiated) { () -> (SelectedClip, [Int64]) in
        let record = try? store.clip(id: selectedID)
        let contents = (try? store.contents(of: selectedID)) ?? []
        let text = contents.first { $0.pasteboardType == PasteboardType.string }
          .flatMap { String(data: $0.value, encoding: .utf8) }
        let image = contents.first { PasteboardType.images.contains($0.pasteboardType) }
          .flatMap { NSImage(data: $0.value) }
        let clip = SelectedClip(
          id: selectedID,
          title: node.title.isEmpty ? (text?.shortened(to: 80) ?? "") : node.title,
          text: text,
          image: image,
          app: node.app,
          timestamp: node.timestamp,
          firstCopied: record?.firstCopiedAt ?? node.timestamp,
          copyCount: record?.copyCount ?? 1,
          isHot: record?.tier == .hot
        )
        return (clip, GraphModel.neighbours(of: selectedID, store: store))
      }.value
      guard !Task.isCancelled, let self, self.selectedID == selectedID else { return }
      self.selected = loaded.0
      self.neighbourIDs = loaded.1
    }
  }

  /// Waits for the current selection to finish loading. For tests.
  func selectionLoaded() async {
    await selectionTask?.value
  }

  nonisolated static func neighbours(of clipID: Int64, store: ArchiveStore) -> [Int64] {
    for kind in [VectorKind.text, .visual] {
      guard let vector = try? store.vector(for: clipID, kind: kind),
            let codes = try? store.binaryCodes(kind: kind),
            let vectors = try? store.allVectors(kind: kind) else { continue }
      let query = Quantizer.normalize(
        QuantizedVector(values: vector.int8, scale: vector.scale, offset: vector.offset).dequantized()
      )
      return KNN.search(query: query, binaryCodes: codes, matrix: VectorMatrix(vectors: vectors), limit: 9)
        .filter { $0.id != clipID && $0.similarity > 0.3 }
        .prefix(8)
        .map(\.id)
    }
    return []
  }

  /// Copies through the app's own clipboard path, so the copy is marked as ours, lands at
  /// the top of the popup, and revives the archived row rather than duplicating it.
  func copySelection() {
    guard let selectedID, let record = try? store.clip(id: selectedID) else { return }
    Clipboard.shared.copy(HistoryItem(record: record))
  }

  /// Crypto-shreds the selected clip. Goes through History when the clip is in the popup,
  /// so the popup and the map never disagree about what exists.
  func deleteSelection() {
    guard let selectedID else { return }
    if let decorator = History.shared.all.first(where: { $0.item.archiveID == selectedID }) {
      History.shared.delete(decorator)
    } else {
      _ = try? store.delete(clipID: selectedID)
    }
    self.selectedID = nil
    nodes.removeAll { $0.id == selectedID }
    matchedIDs.remove(selectedID)
    totalClips = max(totalClips - 1, 0)
    positionedClips = nodes.count
    status = statusLine()
  }

  /// Highlights the selection's neighbours as if they were search results.
  func showSimilar() {
    guard !neighbourIDs.isEmpty else { return }
    searchTask?.cancel()
    searchQuery = ""
    matchedIDs = Set(neighbourIDs + [selectedID].compactMap { $0 })
  }

  // MARK: - Helpers

  static func applicationName(for bundleIdentifier: String) -> String {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
      return bundleIdentifier.split(separator: ".").last.map(String.init) ?? bundleIdentifier
    }
    return NSWorkspace.shared.applicationName(url: url)
  }

  static func applicationIcon(for bundleIdentifier: String?) -> NSImage? {
    guard let bundleIdentifier,
          let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
      return nil
    }
    return NSWorkspace.shared.icon(forFile: url.path)
  }
}
