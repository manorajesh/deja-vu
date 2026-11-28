import AppKit
import DejaVuCore
import SwiftUI

/// The map window: the graph on the system background, a standard toolbar above it, an
/// inspector beside it for the selected clip, and the timeline in a bottom bar.
///
/// The controls are ordinary Mac chrome, so the window behaves like every other one —
/// search in the toolbar, ⌘F to reach it, the inspector resizable, light and dark mode
/// followed — and the graph itself is left entirely to the clips.
struct GraphView: View {
  @State private var model = GraphModel()
  @State private var confirmingDelete = false
  @State private var copiedFlash = false
  @FocusState private var searchFocused: Bool

  var body: some View {
    VStack(spacing: 0) {
      graph
      Divider()
      GraphTimeline(model: model)
    }
    .frame(minWidth: 760, minHeight: 520)
    .inspector(isPresented: inspectorShown) {
      inspector
        .inspectorColumnWidth(min: 280, ideal: 320, max: 460)
    }
    .toolbar { toolbar }
    .searchable(text: $model.searchQuery, placement: .toolbar, prompt: Text("GraphSearchPlaceholder"))
    .modifier(SearchFocus(focused: $searchFocused))
    .onSubmit(of: .search) {
      if let first = model.nodes.first(where: { model.matchedIDs.contains($0.id) }) {
        model.selectedID = first.id
        model.focus(on: first.id)
      }
    }
    .onAppear {
      #if DEBUG
      DebugAutomation.graph = model
      #endif
      model.observeArchive()
      model.load()
      searchFocused = true
    }
    .confirmationDialog(
      Text("GraphDeleteTitle"),
      isPresented: $confirmingDelete,
      titleVisibility: .visible
    ) {
      Button(role: .destructive) { model.deleteSelection() } label: { Text("GraphDeleteConfirm") }
    } message: {
      Text(SecureDeleteGuarantees.summary)
    }
    .background {
      // Keyboard shortcuts with no visible control of their own.
      Group {
        Button("") { searchFocused = true }.keyboardShortcut("f")
        Button("") { model.fit() }.keyboardShortcut("0")
        Button("") { model.zoomStep(1.5) }.keyboardShortcut("=")
        Button("") { model.zoomStep(1 / 1.5) }.keyboardShortcut("-")
        Button("") { model.mode = .meaning }.keyboardShortcut("1")
        Button("") { model.mode = .time }.keyboardShortcut("2")
      }
      .opacity(0)
      .accessibilityHidden(true)
    }
  }

  private var inspectorShown: Binding<Bool> {
    Binding(
      get: { model.selectedID != nil },
      set: { if !$0 { model.selectedID = nil } }
    )
  }

  private var hoveredNode: GraphModel.Node? {
    guard let id = model.hoveredID else { return nil }
    return model.nodes.first { $0.id == id }
  }

  // MARK: - Graph

  private var graph: some View {
    ZStack {
      Color(nsColor: .textBackgroundColor)

      GraphCanvasView(model: model)

      if model.hasLoaded && model.nodes.isEmpty {
        let settling = model.totalClips > 0
        ContentUnavailableView {
          Label {
            Text(settling ? "GraphSettlingTitle" : "GraphEmptyTitle")
          } icon: {
            Image(systemName: settling ? "circle.dotted" : "doc.on.clipboard")
          }
        } description: {
          Text(model.status)
        } actions: {
          if settling {
            ProgressView().controlSize(.small)
          }
        }
        .allowsHitTesting(false)
        .transition(.opacity)
      }

      if let hovered = hoveredNode, hovered.id != model.selectedID {
        hoverLabel(hovered)
      }
    }
    .clipped()
  }

  // MARK: - Toolbar

  @ToolbarContentBuilder
  private var toolbar: some ToolbarContent {
    ToolbarItem(placement: .principal) {
      Picker(selection: $model.mode) {
        Text("GraphModeMeaning").tag(GraphModel.Mode.meaning)
        Text("GraphModeTime").tag(GraphModel.Mode.time)
      } label: {
        Text("GraphModeHelp")
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .help(Text("GraphModeHelp"))
    }
    ToolbarItem(placement: .primaryAction) {
      ControlGroup {
        Button { model.zoomStep(1 / 1.6) } label: { Label { Text("GraphZoomOut") } icon: { Image(systemName: "minus.magnifyingglass") } }
          .help(Text("GraphZoomOut"))
        Button { model.fit() } label: { Label { Text("GraphFit") } icon: { Image(systemName: "arrow.up.left.and.down.right.magnifyingglass") } }
          .help(Text("GraphFit"))
        Button { model.zoomStep(1.6) } label: { Label { Text("GraphZoomIn") } icon: { Image(systemName: "plus.magnifyingglass") } }
          .help(Text("GraphZoomIn"))
      } label: {
        Text("GraphFit")
      }
    }
  }

  // MARK: - Hover

  private func hoverLabel(_ node: GraphModel.Node) -> some View {
    let point = model.toScreen(node.position)
    let flip = point.x > model.viewSize.width - 300
    return VStack(alignment: .leading, spacing: 1) {
      Text(node.title.isEmpty ? String(localized: "GraphUntitled") : node.title.trimmingCharacters(in: .whitespacesAndNewlines))
        .font(.system(size: 12, weight: .medium))
        .lineLimit(2)
      Text(node.timestamp.formatted(.relative(presentation: .named)))
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: 260, alignment: .leading)
    .padding(.horizontal, 9)
    .padding(.vertical, 6)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
    .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
    .fixedSize()
    // Beside the dot, flipping to its left near the right edge.
    .frame(width: 280, alignment: flip ? .trailing : .leading)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .offset(x: flip ? point.x - 294 : point.x + 14, y: point.y - 20)
    .allowsHitTesting(false)
  }

  // MARK: - Inspector

  @ViewBuilder
  private var inspector: some View {
    if let clip = model.selected {
      detail(clip)
    } else {
      ProgressView()
        .controlSize(.small)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private func detail(_ clip: GraphModel.SelectedClip) -> some View {
    VStack(spacing: 0) {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          HStack(alignment: .top, spacing: 10) {
            if let icon = GraphModel.applicationIcon(for: clip.app) {
              Image(nsImage: icon)
                .resizable()
                .frame(width: 32, height: 32)
            }
            VStack(alignment: .leading, spacing: 2) {
              Text(clip.title.isEmpty ? String(localized: "GraphUntitled") : clip.title.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.headline)
                .lineLimit(3)
                .textSelection(.enabled)
              if let app = clip.app {
                Text(GraphModel.applicationName(for: app))
                  .font(.subheadline)
                  .foregroundStyle(.secondary)
              }
            }
          }

          detailBody(clip)

          VStack(alignment: .leading, spacing: 5) {
            metadata("clock", Text(clip.timestamp.formatted(date: .abbreviated, time: .shortened)))
            if clip.copyCount > 1 {
              metadata("repeat", Text(String(format: String(localized: "GraphCopiedTimes"), clip.copyCount)))
              metadata("calendar", Text(String(format: String(localized: "GraphFirstCopied"),
                                               clip.firstCopied.formatted(date: .abbreviated, time: .omitted))))
            }
            metadata(clip.isHot ? "list.bullet.rectangle" : "archivebox",
                     Text(clip.isHot ? "GraphInPopup" : "GraphInArchive"))
          }
          .font(.callout)
          .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
      }

      Divider()

      HStack(spacing: 8) {
        Button {
          model.copySelection()
          withAnimation(.easeOut(duration: 0.15)) { copiedFlash = true }
          Task {
            try? await Task.sleep(for: .seconds(1.2))
            withAnimation(.easeIn(duration: 0.2)) { copiedFlash = false }
          }
        } label: {
          Label {
            Text(copiedFlash ? "GraphCopied" : "GraphCopy")
          } icon: {
            Image(systemName: copiedFlash ? "checkmark" : "doc.on.doc")
          }
          .frame(maxWidth: .infinity)
        }
        .keyboardShortcut(.return, modifiers: [])
        .buttonStyle(.borderedProminent)

        Button {
          model.showSimilar()
        } label: {
          Image(systemName: "point.3.connected.trianglepath.dotted")
        }
        .disabled(model.neighbourIDs.isEmpty)
        .help(Text("GraphShowSimilar"))
        .accessibilityLabel(Text("GraphShowSimilar"))

        Button(role: .destructive) {
          confirmingDelete = true
        } label: {
          Image(systemName: "trash")
        }
        .help(Text("GraphDelete"))
        .accessibilityLabel(Text("GraphDelete"))
      }
      .controlSize(.large)
      .padding(12)
    }
  }

  private func detailBody(_ clip: GraphModel.SelectedClip) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      if let image = clip.image {
        Image(nsImage: image)
          .resizable()
          .aspectRatio(contentMode: .fit)
          .frame(maxHeight: 240)
          .clipShape(RoundedRectangle(cornerRadius: 6))
          .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator, lineWidth: 0.5))
      }
      if let text = clip.text, !text.isEmpty {
        Text(text.shortened(to: 4_000))
          .font(.system(size: 12, design: .monospaced))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(10)
          .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
      }
    }
  }

  private func metadata(_ symbol: String, _ text: Text) -> some View {
    Label { text } icon: { Image(systemName: symbol) }
  }
}

/// ⌘F into the toolbar's search field, where the system lets an app ask for it.
private struct SearchFocus: ViewModifier {
  var focused: FocusState<Bool>.Binding

  func body(content: Content) -> some View {
    if #available(macOS 15.0, *) {
      content.searchFocused(focused)
    } else {
      content
    }
  }
}
