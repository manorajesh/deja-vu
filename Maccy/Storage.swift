import AppKit
import Defaults
import DejaVuCore
import Foundation

/// The app's handle on the encrypted archive.
///
/// Formerly a SwiftData `ModelContainer`. SwiftData is gone because it cannot be encrypted —
/// there is no hook to swap SQLite's pager — and because it offers no FTS5, no aggregates,
/// and no way to do vector arithmetic inside a `#Predicate`. All three are load-bearing here.
///
/// The type keeps its upstream name and shape so the rest of the app barely notices.
///
/// Unlike upstream's `@MainActor` container this is reachable from any thread: `ArchiveStore`
/// serialises its own access, and the capture path, the embedding actor and the maintenance
/// job all need to reach it. Only the pin table is mutable state here, and it takes a lock.
final class Storage: @unchecked Sendable {
  static let shared = Storage()

  let archive: ArchiveStore

  /// How many clips the popup keeps. Everything older is demoted to the archive rather than
  /// deleted — which is the entire point of the fork.
  var hotWindow: Int { max(Defaults[.size], 1) }

  var size: String {
    let bytes = archive.onDiskByteCount
    guard bytes > 1 else { return "" }
    return ByteCountFormatter().string(fromByteCount: bytes)
  }

  /// Pins are a UI concern that upstream stores per item; the archive stores only whether a
  /// clip is pinned, so the assigned key lives alongside it here.
  private var pinsByClip: [Int64: String] = [:]
  private let pinsLock = NSLock()

  private static var directory: URL {
    URL.applicationSupportDirectory.appending(path: "DejaVu")
  }

  init() {
    var directory = Self.directory
    var keyStore: ArchiveKeyStore = KeychainKeyStore()

    #if DEBUG
    if AppDelegate.isTesting {
      // Tests get a throwaway archive and an in-memory key: an unsigned test binary has no
      // usable Keychain, and tests must never touch the user's real history.
      directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("dejavu-uitests-\(UUID().uuidString)")
      keyStore = InMemoryKeyStore()
    }
    #endif

    do {
      archive = try ArchiveStore(directory: directory, keyStore: keyStore)
    } catch {
      // A crash here reads as a bug in the app; it is almost always the Keychain refusing.
      // Say what happened and what to do about it, then stop — carrying on without the
      // archive would mean silently not recording anything.
      Storage.reportFatalOpenFailure(error)
    }
    loadPins()
  }

  /// Shows the failure and terminates. Never returns.
  private static func reportFatalOpenFailure(_ error: Error) -> Never {
    let message = """
      \(error)

      If this app was built locally, its ad-hoc code signature changes on every rebuild, so \
      the Keychain no longer recognises it as the app that stored the key. Either click \
      "Always Allow" on the Keychain prompt, or delete the "com.mano.dejavu.archive" items \
      from Keychain Access and move the archive aside to start fresh.
      """
    if Thread.isMainThread, NSApp != nil {
      let alert = NSAlert()
      alert.alertStyle = .critical
      alert.messageText = "déjà-vu cannot open its archive"
      alert.informativeText = message
      alert.runModal()
    }
    FileHandle.standardError.write(Data(("déjà-vu cannot open its archive: " + message + "\n").utf8))
    exit(1)
  }

  // MARK: - Pins

  private var pinsDefaultsKey: String { "pinAssignments" }

  /// Pins are keyed by archive row id, so a test run's throwaway archive must never share
  /// them with the real one: its ids would land on unrelated real clips.
  private var pinsDefaults: UserDefaults {
    #if DEBUG
    if AppDelegate.isTesting {
      return UserDefaults(suiteName: Defaults.Keys.testingSuiteName) ?? .standard
    }
    #endif
    return .standard
  }

  private func loadPins() {
    pinsLock.lock(); defer { pinsLock.unlock() }
    guard let stored = pinsDefaults.dictionary(forKey: pinsDefaultsKey) as? [String: String] else {
      return
    }
    pinsByClip = stored.reduce(into: [:]) { result, entry in
      if let id = Int64(entry.key) { result[id] = entry.value }
    }
  }

  private func savePins() {
    // Callers already hold `pinsLock`.
    let stored = pinsByClip.reduce(into: [String: String]()) { result, entry in
      result[String(entry.key)] = entry.value
    }
    pinsDefaults.set(stored, forKey: pinsDefaultsKey)
  }

  func pin(forClip clipID: Int64) -> String? {
    pinsLock.lock(); defer { pinsLock.unlock() }
    return pinsByClip[clipID]
  }

  func setPin(_ pin: String?, forClip clipID: Int64) {
    pinsLock.lock()
    pinsByClip[clipID] = pin
    savePins()
    pinsLock.unlock()
    try? archive.setPinned(pin != nil, clipID: clipID)
  }

  func forgetPin(forClip clipID: Int64) {
    pinsLock.lock(); defer { pinsLock.unlock() }
    guard pinsByClip.removeValue(forKey: clipID) != nil else { return }
    savePins()
  }

  // MARK: - Maintenance

  /// Sweeps blobs that an interrupted delete left with no clip referencing them.
  ///
  /// Replaces upstream's orphaned-`HistoryItemContent` cleanup: reference counting handles
  /// the normal path, and this is the safety net for a crash between two statements.
  func cleanupOrphanedContents() throws -> Int {
    try archive.pruneOrphanedBlobs()
  }

  // Titles stored before the sanitization in `HistoryItem.generateTitle()` may
  // contain scalars that hang CoreText on macOS 26. Such an item makes the app
  // spin at 100% CPU on every launch without ever drawing its window, so the
  // store has to be healed before the history is first rendered.
  // See https://github.com/p0deje/Maccy/issues/1520.
  func sanitizeTitles() throws -> Int {
    var repaired = 0
    let rows = try archive.queue.read { db in
      try db.query("SELECT id, title FROM clips WHERE title != '';")
    }
    for row in rows {
      guard let id = row.int("id"), let title = row.string("title"),
            title.containsScalarsUnsafeForTitleLayout else {
        continue
      }
      try archive.setTitle(title.removingScalarsUnsafeForTitleLayout(), clipID: id)
      repaired += 1
    }
    return repaired
  }

  /// Moves everything past the hot window into the archive, normalising on the way.
  @discardableResult
  func demoteStaleClips() -> NormalizationResult {
    (try? archive.demoteToArchive(keepingHot: hotWindow)) ?? NormalizationResult()
  }
}
