import Defaults
import DejaVuCore
import Foundation
import IOKit.ps
import Logging

extension Notification.Name {
  /// Posted on the main thread whenever clips gain or change positions on the map.
  static let archiveLayoutChanged = Notification.Name("com.mano.dejavu.archiveLayoutChanged")
}

/// The embedders the whole app shares. One instance each: the sentence model is not free
/// to load, and the graph's search box must embed queries in exactly the space the
/// pipeline embedded the archive in.
enum Embedders {
  static let text: any TextEmbedder = AppleSentenceEmbedder.best()
  static let image: any ImageEmbedder = VisionFeaturePrintEmbedder()
}

/// Runs the expensive background work: embedding, graph layout, image tiering, and the
/// page-level hygiene that follows deletions.
///
/// Scheduling lives on the main actor; the work itself never does. Every pass runs in a
/// detached utility-priority task, because a relayout of a few thousand clips takes long
/// enough to drop frames, and the popup must never stutter for the sake of the map.
///
/// None of it may ever run on the capture path, and the expensive parts — relayout,
/// re-encoding images — wait for mains power.
@MainActor
final class MaintenanceCoordinator {
  static let shared = MaintenanceCoordinator()

  private let logger = Logger(label: "com.mano.dejavu.maintenance")
  private var timer: Timer?
  private var isRunning = false
  private var rerunRequested = false
  private var pendingKick: Task<Void, Never>?

  /// The heartbeat. New copies do not wait for it — see `clipAdded()`.
  private let interval: TimeInterval = 120
  private let relayoutInterval: TimeInterval = 3_600
  private var lastRelayout: Date = .distantPast
  /// Set when the map has to be rebuilt from scratch (a model change), or when enough clips
  /// have been placed incrementally that the layout deserves a proper settle.
  private var needsRelayout = false
  private var placedSinceRelayout = 0
  private var lastTiering: Date = .distantPast
  private let tieringInterval: TimeInterval = 6 * 3_600

  private var store: ArchiveStore { Storage.shared.archive }

  func start() {
    guard timer == nil else { return }
    timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
      Task { @MainActor in await self?.run() }
    }
    Task { @MainActor in
      await invalidateStaleVectors()
      await run()
    }
  }

  func stop() {
    timer?.invalidate()
    timer = nil
  }

  /// A new clip was captured. Puts it on the map within a few seconds instead of at the
  /// next heartbeat, debounced so a burst of copies costs one pass.
  func clipAdded() {
    pendingKick?.cancel()
    pendingKick = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(3))
      guard !Task.isCancelled else { return }
      await self?.run()
    }
  }

  /// True when the machine is on mains power. Battery state is the closest thing to an
  /// "is it acceptable to spend energy" signal that does not require guessing at user intent.
  nonisolated static var isOnPower: Bool {
    guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
      return true
    }
    for source in sources {
      guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue()
              as? [String: Any] else { continue }
      if let state = description[kIOPSPowerSourceStateKey] as? String {
        return state == kIOPSACPowerValue
      }
    }
    return true
  }

  /// Vectors from a different model are not comparable with new ones, and positions
  /// learned in the old space would only preserve structure that no longer exists.
  private func invalidateStaleVectors() async {
    let store = store
    let textModel = Embedders.text.modelVersion
    let imageModel = Embedders.image.modelVersion
    let invalidated = await Task.detached(priority: .utility) { () -> Int in
      let text = (try? store.invalidateEmbeddings(notMatching: textModel)) ?? 0
      let visual = (try? store.invalidateVisualEmbeddings(notMatching: imageModel)) ?? 0
      if text > 0 { try? store.resetLayout() }
      return text + visual
    }.value
    if invalidated > 0 {
      logger.info("Embedding model changed; re-embedding \(invalidated) vectors and rebuilding the map")
      needsRelayout = true
    }
  }

  private func run() async {
    guard !isRunning else {
      rerunRequested = true
      return
    }
    isRunning = true
    defer {
      isRunning = false
      if rerunRequested {
        rerunRequested = false
        Task { @MainActor in await run() }
      }
    }

    let layoutVersion = (try? store.currentLayoutVersion()) ?? 0
    let placed = await embedAndPlace()
    placedSinceRelayout += placed
    if placed > 0 || ((try? store.currentLayoutVersion()) ?? 0) != layoutVersion {
      NotificationCenter.default.post(name: .archiveLayoutChanged, object: nil)
    }

    guard Self.isOnPower else { return }
    await relayoutIfDue()
    await tierIfDue()
  }

  /// Embeds what is pending and puts it on the map. Returns how many clips were placed.
  ///
  /// Placement is incremental — new clips land beside their neighbours and nothing else
  /// moves — unless the map is empty or a large share of the archive is unplaced (after an
  /// import, or a model change), in which case a full layout is both faster and far better.
  private func embedAndPlace() async -> Int {
    let store = store
    let logger = logger
    let floor = Embedders.text.similarityFloor
    let imageFloor = Embedders.image.similarityFloor
    let result = await Task.detached(priority: .utility) { () -> (placed: Int, backlog: Bool, rebuilt: Bool) in
      do {
        // A time budget rather than a batch count: the sentence model is fast enough that
        // a few hundred clips fit comfortably in one pass.
        let deadline = Date().addingTimeInterval(3)
        let pipeline = EmbeddingPipeline(store: store, embedder: Embedders.text)
        let text = try await pipeline.drain(shouldContinue: { Date() < deadline })
        var visual = VisualBatchResult()
        while Date() < deadline {
          let batch = try store.processVisualBatch(embedder: Embedders.image)
          visual.embedded += batch.embedded
          visual.failed += batch.failed
          if batch.processed == 0 { break }
        }
        if text.processed > 0 || visual.embedded > 0 {
          logger.info("""
            Embedded \(text.embedded) texts (\(text.reusedFromNeighbour) reused, \
            \(text.skippedStructured) structured, \(text.failed) failed), \(visual.embedded) images
            """)
        }
        let backlog = try store.pendingEmbeddingCount() > 0 || store.pendingVisualCount() > 0

        let builder = GraphBuilder(store: store, similarityFloor: floor, visualFloor: imageFloor)
        let unplaced = try store.unplacedClipIDs(limit: 100_000)
        guard !unplaced.isEmpty else { return (0, backlog, false) }
        let placedAlready = try store.layout().count
        if !backlog, placedAlready == 0 || unplaced.count > max(150, placedAlready / 4) {
          let rebuilt = try builder.rebuild()
          logger.info("Laid out \(rebuilt.nodes) clips from scratch")
          return (unplaced.count, backlog, true)
        }
        // While a backlog is still embedding, place only the clips whose neighbours are
        // already on the map; the full layout follows once the backlog is done.
        if placedAlready == 0 { return (0, backlog, false) }
        return (try builder.placeNewClips(Array(unplaced.prefix(2_000))), backlog, false)
      } catch {
        logger.error("Embedding pass failed: \(String(reflecting: error))")
        return (0, false, false)
      }
    }.value

    if result.rebuilt {
      lastRelayout = Date()
      placedSinceRelayout = 0
      needsRelayout = false
    }
    // A backlog drains back to back rather than waiting for the heartbeat.
    if result.backlog {
      rerunRequested = true
    }
    return result.rebuilt ? 0 : result.placed
  }

  private func relayoutIfDue() async {
    let elapsed = Date().timeIntervalSince(lastRelayout)
    let due = needsRelayout
      || (placedSinceRelayout > 0 && elapsed >= relayoutInterval)
      || (placedSinceRelayout >= 50 && elapsed >= 60)
    guard due else { return }

    let store = store
    let logger = logger
    let floor = Embedders.text.similarityFloor
    let imageFloor = Embedders.image.similarityFloor
    // Do not lay out a half-embedded archive from scratch; the map would only be thrown
    // away again once the backlog finishes.
    let backlog = await Task.detached(priority: .utility) {
      (try? store.pendingEmbeddingCount()) ?? 0
    }.value
    guard backlog == 0 else { return }

    lastRelayout = Date()
    needsRelayout = false
    placedSinceRelayout = 0
    let succeeded = await Task.detached(priority: .utility) { () -> Bool in
      do {
        let result = try GraphBuilder(store: store, similarityFloor: floor, visualFloor: imageFloor).rebuild()
        logger.info("Relayout: \(result.nodes) nodes, \(result.edges) edges, mean drift \(result.meanDrift)")
        return true
      } catch {
        logger.error("Relayout failed: \(String(reflecting: error))")
        return false
      }
    }.value
    if succeeded {
      NotificationCenter.default.post(name: .archiveLayoutChanged, object: nil)
    }
  }

  private func tierIfDue() async {
    guard Date().timeIntervalSince(lastTiering) >= tieringInterval else { return }
    lastTiering = Date()
    let store = store
    let logger = logger
    let tieringEnabled = Defaults[.imageTieringEnabled]
    await Task.detached(priority: .background) {
      do {
        Storage.shared.demoteStaleClips()
        // Re-encoding is irreversible, so it only ever runs once the user has seen and
        // accepted the preview.
        if tieringEnabled {
          let plan = try store.planImageTiering(limit: 200)
          if !plan.isEmpty {
            let result = try store.applyImageTiering(plan, shouldContinue: { Self.isOnPower })
            logger.info("Image tiering reclaimed \(result.bytesSaved) bytes across \(result.clipsProcessed) clips")
          }
        }
        _ = try store.pruneOrphanedBlobs()
        try store.reclaimSpace()
      } catch {
        logger.error("Tiering pass failed: \(String(reflecting: error))")
      }
    }.value
  }
}
