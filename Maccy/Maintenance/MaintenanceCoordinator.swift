import Defaults
import DejaVuCore
import Foundation
import Logging
import IOKit.ps

/// Runs the expensive background work: embedding, graph layout, image tiering, and the
/// page-level hygiene that follows deletions.
///
/// Everything here is deferrable by design. None of it may ever run on the capture path —
/// deciding what to normalise or embed while the user is waiting for a paste is exactly the
/// mistake this architecture exists to avoid — and none of it should run while the machine
/// is on battery, because re-encoding a year of screenshots is not worth someone's flight.
@MainActor
final class MaintenanceCoordinator {
  static let shared = MaintenanceCoordinator()

  private let logger = Logger(label: "com.mano.dejavu.maintenance")
  private var timer: Timer?
  private var isRunning = false
  private var pipeline: EmbeddingPipeline?

  /// Frequent enough that a new clip is placed on the map within a couple of minutes,
  /// rare enough to be invisible.
  private let interval: TimeInterval = 120
  /// The full relayout is far more expensive than a batch of embeddings, so it runs on its
  /// own much slower schedule.
  private let relayoutInterval: TimeInterval = 3_600
  private var lastRelayout: Date = .distantPast
  private var lastTiering: Date = .distantPast
  private let tieringInterval: TimeInterval = 6 * 3_600

  private var store: ArchiveStore { Storage.shared.archive }

  func start() {
    guard timer == nil else { return }
    timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
      Task { @MainActor in await self?.runIfIdle() }
    }
    Task { @MainActor in await runIfIdle() }
  }

  func stop() {
    timer?.invalidate()
    timer = nil
  }

  /// True when the machine is on mains power. Battery state is the closest thing to an
  /// "is it acceptable to spend energy" signal that does not require guessing at user intent.
  static var isOnPower: Bool {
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

  private func runIfIdle() async {
    guard !isRunning else { return }
    isRunning = true
    defer { isRunning = false }

    // Embedding is cheap enough per batch to run on battery; everything below is not.
    await runEmbedding()

    guard Self.isOnPower else { return }

    await runLayoutIfDue()
    await runTieringIfDue()
  }

  private func runEmbedding() async {
    let pipeline = pipeline ?? EmbeddingPipeline(store: store, embedder: HashingEmbedder())
    self.pipeline = pipeline
    do {
      let pending = try store.pendingEmbeddingCount()
      guard pending > 0 else { return }
      // A few batches per tick: enough to keep up with ordinary copying, small enough that
      // a large backfill spreads over many ticks instead of pinning a core.
      var batches = 0
      let result = try await pipeline.drain(shouldContinue: {
        defer { batches += 1 }
        return batches < 4
      })
      if result.processed > 0 {
        logger.info("""
          Embedded \(result.embedded), reused \(result.reusedFromNeighbour), \
          skipped \(result.skippedStructured) structured
          """)
      }
      await placeNewlyEmbedded()
    } catch {
      logger.error("Embedding pass failed: \(String(reflecting: error))")
    }
  }

  /// Puts freshly embedded clips on the map without moving anything already there.
  private func placeNewlyEmbedded() async {
    let builder = GraphBuilder(store: store)
    do {
      let unplaced = try store.queue.read { db in
        try db.query("""
          SELECT v.clip_id AS clip_id FROM clip_vectors v
          LEFT JOIN clip_layout l ON l.clip_id = v.clip_id
          WHERE l.clip_id IS NULL LIMIT 64;
          """).compactMap { $0.int("clip_id") }
      }
      for clipID in unplaced {
        _ = try builder.placeNewClip(clipID)
      }
      if !unplaced.isEmpty {
        logger.info("Placed \(unplaced.count) newly embedded clips on the map")
      }
    } catch {
      logger.error("Placing new clips failed: \(String(reflecting: error))")
    }
  }

  private func runLayoutIfDue() async {
    guard Date().timeIntervalSince(lastRelayout) >= relayoutInterval else { return }
    lastRelayout = Date()
    do {
      let result = try GraphBuilder(store: store).rebuild()
      logger.info("Relayout: \(result.nodes) nodes, \(result.edges) edges, mean drift \(result.meanDrift)")
    } catch {
      logger.error("Relayout failed: \(String(reflecting: error))")
    }
  }

  private func runTieringIfDue() async {
    guard Date().timeIntervalSince(lastTiering) >= tieringInterval else { return }
    lastTiering = Date()
    do {
      Storage.shared.demoteStaleClips()
      // Re-encoding is irreversible, so it only ever runs once the user has seen and
      // accepted the preview.
      if Defaults[.imageTieringEnabled] {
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
  }
}
