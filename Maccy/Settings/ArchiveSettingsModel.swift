import AppKit
import Defaults
import DejaVuCore
import Foundation
import Observation

/// Drives the archive settings pane.
///
/// The panels here are the sandbox's only route to the filesystem: a sandboxed app cannot
/// reach Maccy's container or write an export anywhere on its own, and the user's selection
/// in `NSOpenPanel`/`NSSavePanel` is what grants the exception.
@Observable
@MainActor
final class ArchiveSettingsModel {
  private(set) var summary = ""
  private(set) var embeddingSummary: String?
  private(set) var importPreview: MaccyImportPreview?
  private(set) var importMessage: String?
  private(set) var exportMessage: String?
  private(set) var tieringPreview: String?
  private(set) var isWorking = false
  var usingLegacyKeychain: Bool { KeychainKeyStore.usedLegacyKeychain.get() }

  private var importSource: MaccyImportSource?
  private var store: ArchiveStore { Storage.shared.archive }

  func refresh() {
    do {
      let total = try store.clipCount()
      let hot = try store.clipCount(tier: .hot)
      summary = String(
        format: NSLocalizedString("ArchiveStatsFormat", tableName: "ArchiveSettings", comment: ""),
        total, hot, Storage.shared.size
      )
      let pending = try store.pendingEmbeddingCount()
      let vectors = try store.queue.read {
        try $0.scalar("SELECT COUNT(*) FROM clip_vectors;").intValue ?? 0
      }
      embeddingSummary = String(
        format: NSLocalizedString("EmbeddingStatsFormat", tableName: "ArchiveSettings", comment: ""),
        Int(vectors), pending
      )
    } catch {
      summary = "\(error)"
    }
  }

  // MARK: - Import

  func chooseImportSource() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    panel.message = NSLocalizedString("ImportPanelMessage", tableName: "ArchiveSettings", comment: "")
    guard panel.runModal() == .OK, let url = panel.url else { return }

    do {
      let source = try MaccyImportSource.detect(at: url)
      let preview = try MaccyImporter.preview(source)
      importSource = source
      importPreview = preview

      var message = String(
        format: NSLocalizedString("ImportPreviewFormat", tableName: "ArchiveSettings", comment: ""),
        preview.clipCount, preview.representationCount, preview.pinnedCount
      )
      if preview.hasWriteAheadLog {
        // Worth saying explicitly: the newest clips live in the WAL, and a Maccy that is
        // still running has not written them to the main file yet.
        message += "\n" + NSLocalizedString("ImportWALNote", tableName: "ArchiveSettings", comment: "")
      }
      importMessage = message
    } catch {
      importPreview = nil
      importSource = nil
      importMessage = "\(error)"
    }
  }

  func runImport() {
    guard let source = importSource else { return }
    isWorking = true
    importMessage = NSLocalizedString("ImportRunning", tableName: "ArchiveSettings", comment: "")
    let store = store
    Task {
      defer { isWorking = false }
      do {
        // Off the main actor: an import is tens of thousands of inserts, and the settings
        // window — and the popup — must stay responsive while it runs.
        let result = try await Task.detached(priority: .userInitiated) {
          try MaccyImporter.import(source, into: store)
        }.value
        importMessage = String(
          format: NSLocalizedString("ImportDoneFormat", tableName: "ArchiveSettings", comment: ""),
          result.imported, result.skippedDuplicates, result.failed
        )
        importPreview = nil
        importSource = nil
        refresh()
        // Imported clips go straight into the archive; let the map find them now.
        MaintenanceCoordinator.shared.clipAdded()
      } catch {
        importMessage = "\(error)"
      }
    }
  }

  // MARK: - Tiering

  func previewTiering() {
    do {
      let plan = try store.planImageTiering(limit: 2_000)
      let bytes = plan.reduce(Int64(0)) { $0 + $1.currentBytes }
      let lossless = plan.filter(\.textHeavy).count
      tieringPreview = String(
        format: NSLocalizedString("TieringPreviewFormat", tableName: "ArchiveSettings", comment: ""),
        plan.count, ByteCountFormatter().string(fromByteCount: bytes), lossless
      )
    } catch {
      tieringPreview = "\(error)"
    }
  }

  // MARK: - Export

  func exportBundle() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.prompt = NSLocalizedString("ExportHere", tableName: "ArchiveSettings", comment: "")
    panel.message = NSLocalizedString("ExportPanelMessage", tableName: "ArchiveSettings", comment: "")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    guard confirmExport(to: url) else { return }

    isWorking = true
    exportMessage = NSLocalizedString("ExportRunning", tableName: "ArchiveSettings", comment: "")
    let store = store
    Task {
      defer { isWorking = false }
      do {
        let result = try await Task.detached(priority: .userInitiated) {
          try Exporter.export(from: store, to: url)
        }.value
        exportMessage = String(
          format: NSLocalizedString("ExportDoneFormat", tableName: "ArchiveSettings", comment: ""),
          result.clipsWritten, result.blobsWritten, result.directory?.lastPathComponent ?? ""
        )
      } catch {
        exportMessage = "\(error)"
      }
    }
  }

  func exportPlainDatabase() {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "deja-vu-history.sqlite"
    panel.message = NSLocalizedString("ExportPanelMessage", tableName: "ArchiveSettings", comment: "")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    guard confirmExport(to: url.deletingLastPathComponent()) else { return }

    isWorking = true
    let store = store
    Task {
      defer { isWorking = false }
      do {
        try await Task.detached(priority: .userInitiated) {
          try Exporter.exportPlainDatabase(from: store, to: url)
        }.value
        exportMessage = String(
          format: NSLocalizedString("ExportDatabaseDoneFormat", tableName: "ArchiveSettings", comment: ""),
          url.lastPathComponent
        )
      } catch {
        exportMessage = "\(error)"
      }
    }
  }

  /// An explicit description of what is about to be written, not a checkbox.
  ///
  /// Export is the one operation that turns the whole archive back into plaintext, in a
  /// location the user picks — which may be a folder that syncs. That deserves a sentence
  /// saying so, and a louder one when the destination is a known sync folder.
  private func confirmExport(to destination: URL) -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = NSLocalizedString("ExportConfirmTitle", tableName: "ArchiveSettings", comment: "")

    let clipCount = (try? store.clipCount()) ?? 0
    var body = String(
      format: NSLocalizedString("ExportConfirmBody", tableName: "ArchiveSettings", comment: ""),
      clipCount
    )
    if let warning = SyncFolderDetector.warning(for: destination) {
      body += "\n\n⚠︎ " + warning
    }
    alert.informativeText = body
    alert.addButton(withTitle: NSLocalizedString("ExportConfirmProceed", tableName: "ArchiveSettings", comment: ""))
    alert.addButton(withTitle: NSLocalizedString("Cancel", tableName: "ArchiveSettings", comment: ""))
    return alert.runModal() == .alertFirstButtonReturn
  }
}
