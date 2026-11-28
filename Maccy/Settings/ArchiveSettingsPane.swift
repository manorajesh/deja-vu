import Defaults
import DejaVuCore
import Settings
import SwiftUI
import UniformTypeIdentifiers

/// Everything the archive adds on top of Maccy, in one place: what it holds, how to get an
/// existing Maccy history into it, how to get everything back out, and honest wording about
/// what deleting actually guarantees.
struct ArchiveSettingsPane: View {
  @State private var model = ArchiveSettingsModel()

  var body: some View {
    Settings.Container(contentWidth: 410) {
      Settings.Section(title: NSLocalizedString("ArchiveStatsTitle", tableName: "ArchiveSettings", comment: "")) {
        VStack(alignment: .leading, spacing: 6) {
          Text(model.summary).font(.callout)
            .fixedSize(horizontal: false, vertical: true)
          if let embedding = model.embeddingSummary {
            Text(embedding).font(.caption).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          if model.usingLegacyKeychain {
            Label(
              NSLocalizedString("LegacyKeychainWarning", tableName: "ArchiveSettings", comment: ""),
              systemImage: "exclamationmark.triangle"
            )
            .font(.caption)
            .foregroundStyle(.orange)
          }
          HStack {
            Button(NSLocalizedString("OpenMap", tableName: "ArchiveSettings", comment: "")) {
              AppState.shared.openGraph()
            }
            Button(NSLocalizedString("Refresh", tableName: "ArchiveSettings", comment: "")) { model.refresh() }
          }
          .controlSize(.small)
        }
      }

      Settings.Section(title: NSLocalizedString("ImportTitle", tableName: "ArchiveSettings", comment: "")) {
        VStack(alignment: .leading, spacing: 8) {
          Text("ImportExplanation", tableName: "ArchiveSettings")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          HStack {
            Button(NSLocalizedString("ChooseFolder", tableName: "ArchiveSettings", comment: "")) {
              model.chooseImportSource()
            }
            .disabled(model.isWorking)
            if let preview = model.importPreview {
              Button(String(format: NSLocalizedString("ImportCount", tableName: "ArchiveSettings", comment: ""),
                            preview.clipCount)) {
                model.runImport()
              }
              .buttonStyle(.borderedProminent)
              .disabled(model.isWorking)
            }
          }
          if let message = model.importMessage {
            Text(message).font(.caption).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }

      Settings.Section(title: NSLocalizedString("TieringTitle", tableName: "ArchiveSettings", comment: "")) {
        VStack(alignment: .leading, spacing: 8) {
          Defaults.Toggle(key: .imageTieringEnabled) {
            Text("TieringToggle", tableName: "ArchiveSettings")
          }
          Text("TieringExplanation", tableName: "ArchiveSettings")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          if let plan = model.tieringPreview {
            Text(plan).font(.caption).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          Button(NSLocalizedString("PreviewTiering", tableName: "ArchiveSettings", comment: "")) {
            model.previewTiering()
          }
          .controlSize(.small)
          .disabled(model.isWorking)
        }
      }

      Settings.Section(title: NSLocalizedString("ExportTitle", tableName: "ArchiveSettings", comment: "")) {
        VStack(alignment: .leading, spacing: 8) {
          Text("ExportWarning", tableName: "ArchiveSettings")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          HStack {
            Button(NSLocalizedString("ExportBundle", tableName: "ArchiveSettings", comment: "")) {
              model.exportBundle()
            }
            .disabled(model.isWorking)
            Button(NSLocalizedString("ExportDatabase", tableName: "ArchiveSettings", comment: "")) {
              model.exportPlainDatabase()
            }
            .disabled(model.isWorking)
          }
          if let message = model.exportMessage {
            Text(message).font(.caption).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }

      Settings.Section(title: NSLocalizedString("DeleteTitle", tableName: "ArchiveSettings", comment: "")) {
        VStack(alignment: .leading, spacing: 6) {
          ForEach(SecureDeleteGuarantees.bullets, id: \.self) { bullet in
            HStack(alignment: .top, spacing: 6) {
              Text("•")
              Text(bullet).fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }
      }
    }
    .onAppear { model.refresh() }
  }
}
