import AppKit
import DejaVuCore
import SwiftUI

/// The map window: a dark field of light with a few floating glass controls over it.
///
/// Everything the user touches floats — search at the top, the timeline at the bottom, the
/// selected clip in a card at the side — so the map itself always runs edge to edge.
struct GraphView: View {
  @State private var model = GraphModel()
  @State private var confirmingDelete = false
  @State private var copiedFlash = false
  @FocusState private var searchFocused: Bool

  var body: some View {
    ZStack {
      Backdrop()

      GraphCanvasView(model: model)
        .ignoresSafeArea()

      if model.hasLoaded && model.nodes.isEmpty {
        EmptyMap(settling: model.totalClips > 0, status: model.status)
          .transition(.opacity)
      }

      VStack(spacing: 0) {
        topBar
          .padding(.top, 10)
        Spacer(minLength: 0)
        HStack(alignment: .bottom, spacing: 12) {
          if !model.apps.isEmpty {
            legend
          }
          Spacer(minLength: 0)
          zoomControls
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        GraphTimeline(model: model)
          .padding(.horizontal, 16)
          .padding(.bottom, 16)
      }

      HStack {
        Spacer()
        if let selected = model.selected {
          VStack {
            detailCard(selected)
              .frame(width: 320)
            Spacer(minLength: 0)
          }
          .padding(.trailing, 16)
          .padding(.top, 64)
          .padding(.bottom, 170)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
      }
      .animation(.spring(duration: 0.35, bounce: 0.12), value: model.selected?.id)

      if let hovered = hoveredNode, hovered.id != model.selectedID {
        hoverLabel(hovered)
      }
    }
    .frame(minWidth: 760, minHeight: 520)
    .preferredColorScheme(.dark)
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

  private var hoveredNode: GraphModel.Node? {
    guard let id = model.hoveredID else { return nil }
    return model.nodes.first { $0.id == id }
  }

  // MARK: - Top bar

  private var topBar: some View {
    HStack(spacing: 10) {
      HStack(spacing: 8) {
        Image(systemName: "sparkle.magnifyingglass")
          .foregroundStyle(.white.opacity(0.7))
        TextField(text: $model.searchQuery) {
          Text("GraphSearchPlaceholder")
        }
        .textFieldStyle(.plain)
        .focused($searchFocused)
        .onSubmit {
          if let first = model.nodes.first(where: { model.matchedIDs.contains($0.id) }) {
            model.selectedID = first.id
            model.focus(on: first.id)
          }
        }
        if model.isSearching {
          ProgressView().controlSize(.small)
        } else if !model.searchQuery.isEmpty || !model.matchedIDs.isEmpty {
          Text(String(format: String(localized: "GraphMatchCount"), model.matchedIDs.count))
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.6))
          Button {
            model.searchQuery = ""
          } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.5))
          }
          .buttonStyle(.plain)
          .help(Text("GraphClearSearch"))
        }
      }
      .padding(.horizontal, 14)
      .frame(height: 36)
      .frame(maxWidth: 440)
      .glassSurface(Capsule(), interactive: true)

      Picker(selection: $model.mode) {
        Label { Text("GraphModeMeaning") } icon: { Image(systemName: "circle.hexagongrid") }.tag(GraphModel.Mode.meaning)
        Label { Text("GraphModeTime") } icon: { Image(systemName: "hurricane") }.tag(GraphModel.Mode.time)
      } label: {
        EmptyView()
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .tint(Aurora.violet)
      .frame(width: 190)
      .help(Text("GraphModeHelp"))
    }
    .padding(.horizontal, 84) // clear of the traffic lights
  }

  // MARK: - Zoom and legend

  private var zoomControls: some View {
    HStack(spacing: 2) {
      chromeButton("minus", help: "GraphZoomOut") { model.zoomStep(1 / 1.6) }
      chromeButton("arrow.up.left.and.down.right.magnifyingglass", help: "GraphFit") { model.fit() }
      chromeButton("plus", help: "GraphZoomIn") { model.zoomStep(1.6) }
    }
    .padding(3)
    .glassSurface(Capsule())
  }

  private func chromeButton(_ symbol: String, help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 12, weight: .semibold))
        .frame(width: 30, height: 26)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .foregroundStyle(.white.opacity(0.85))
    .help(Text(help))
    .accessibilityLabel(Text(help))
  }

  private var legend: some View {
    HStack(spacing: 12) {
      ForEach(model.apps) { app in
        HStack(spacing: 5) {
          Circle()
            .fill(Color(nsColor: GraphPalette.colour(app.colour)))
            .frame(width: 7, height: 7)
            .shadow(color: Color(nsColor: GraphPalette.colour(app.colour)), radius: 4)
          Text(app.name)
            .lineLimit(1)
        }
      }
    }
    .font(.system(size: 11, weight: .medium))
    .foregroundStyle(.white.opacity(0.75))
    .padding(.horizontal, 12)
    .frame(height: 32)
    .glassSurface(Capsule())
    .accessibilityElement(children: .combine)
  }

  // MARK: - Hover

  private func hoverLabel(_ node: GraphModel.Node) -> some View {
    let point = model.toScreen(node.position)
    return VStack(alignment: .leading, spacing: 2) {
      Text(node.title.isEmpty ? String(localized: "GraphUntitled") : node.title.trimmingCharacters(in: .whitespacesAndNewlines))
        .font(.system(size: 12, weight: .medium))
        .lineLimit(2)
      Text(node.timestamp.formatted(.relative(presentation: .named)))
        .font(.system(size: 10))
        .foregroundStyle(.white.opacity(0.6))
    }
    .frame(maxWidth: 260, alignment: .leading)
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .glassSurface(RoundedRectangle(cornerRadius: 10, style: .continuous))
    .fixedSize()
    // Beside the splat, flipping to its left near the window's right edge.
    .frame(width: 280, alignment: point.x > model.viewSize.width - 320 ? .trailing : .leading)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .offset(x: point.x > model.viewSize.width - 320 ? point.x - 294 : point.x + 14, y: point.y - 22)
    .allowsHitTesting(false)
  }

  // MARK: - Detail

  private func detailCard(_ clip: GraphModel.SelectedClip) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .top, spacing: 10) {
        if let icon = GraphModel.applicationIcon(for: clip.app) {
          Image(nsImage: icon)
            .resizable()
            .frame(width: 28, height: 28)
        }
        VStack(alignment: .leading, spacing: 2) {
          Text(clip.title.isEmpty ? String(localized: "GraphUntitled") : clip.title.trimmingCharacters(in: .whitespacesAndNewlines))
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(3)
          if let app = clip.app {
            Text(GraphModel.applicationName(for: app))
              .font(.caption)
              .foregroundStyle(.white.opacity(0.6))
          }
        }
        Spacer(minLength: 0)
        Button {
          model.selectedID = nil
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 10, weight: .bold))
            .frame(width: 22, height: 22)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(0.6))
        .help(Text("GraphCloseDetail"))
        .accessibilityLabel(Text("GraphCloseDetail"))
      }
      .padding(14)

      // Hug short clips; scroll long ones.
      ViewThatFits(in: .vertical) {
        detailBody(clip)
        ScrollView { detailBody(clip) }
          .scrollIndicators(.automatic)
      }

      VStack(alignment: .leading, spacing: 4) {
        metadata("clock", Text(clip.timestamp.formatted(date: .abbreviated, time: .shortened)))
        if clip.copyCount > 1 {
          metadata("repeat", Text(String(format: String(localized: "GraphCopiedTimes"), clip.copyCount))
            + Text(verbatim: " · ")
            + Text(String(format: String(localized: "GraphFirstCopied"),
                          clip.firstCopied.formatted(date: .abbreviated, time: .omitted))))
        }
        metadata(clip.isHot ? "list.bullet.rectangle" : "archivebox",
                 Text(clip.isHot ? "GraphInPopup" : "GraphInArchive"))
      }
      .font(.caption)
      .foregroundStyle(.white.opacity(0.6))
      .padding(.horizontal, 14)
      .padding(.top, 10)

      HStack(spacing: 8) {
        Button {
          model.copySelection()
          withAnimation(.easeOut(duration: 0.2)) { copiedFlash = true }
          Task {
            try? await Task.sleep(for: .seconds(1.2))
            withAnimation(.easeIn(duration: 0.3)) { copiedFlash = false }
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
        .modifier(ProminentGlassButton())

        Button {
          model.showSimilar()
        } label: {
          Image(systemName: "point.3.connected.trianglepath.dotted")
        }
        .modifier(GlassButton())
        .disabled(model.neighbourIDs.isEmpty)
        .help(Text("GraphShowSimilar"))
        .accessibilityLabel(Text("GraphShowSimilar"))

        Button(role: .destructive) {
          confirmingDelete = true
        } label: {
          Image(systemName: "trash")
        }
        .modifier(GlassButton())
        .help(Text("GraphDelete"))
        .accessibilityLabel(Text("GraphDelete"))
      }
      .controlSize(.large)
      .padding(14)
    }
    .glassSurface(RoundedRectangle(cornerRadius: 22, style: .continuous))
  }

  private func detailBody(_ clip: GraphModel.SelectedClip) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      if let image = clip.image {
        Image(nsImage: image)
          .resizable()
          .aspectRatio(contentMode: .fit)
          .frame(maxHeight: 200)
          .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
      }
      if let text = clip.text, !text.isEmpty {
        Text(text.shortened(to: 4_000))
          .font(.system(size: 12, design: .monospaced))
          .foregroundStyle(.white.opacity(0.88))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(10)
          .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      }
    }
    .padding(.horizontal, 14)
  }

  private func metadata(_ symbol: String, _ text: Text) -> some View {
    HStack(spacing: 6) {
      Image(systemName: symbol).frame(width: 14)
      text
    }
  }
}

/// The night sky behind the map: deep indigo with the icon's aurora barely glowing at the
/// edges, so the splats have something to be light against.
private struct Backdrop: View {
  var body: some View {
    ZStack {
      Aurora.night
      RadialGradient(colors: [Aurora.indigo.opacity(0.9), .clear], center: .center, startRadius: 0, endRadius: 700)
      GeometryReader { geometry in
        let size = geometry.size
        ZStack {
          Ellipse().fill(Aurora.violet.opacity(0.28))
            .frame(width: size.width * 0.7, height: size.height * 0.5)
            .position(x: size.width * 0.15, y: size.height * 1.0)
          Ellipse().fill(Aurora.magenta.opacity(0.18))
            .frame(width: size.width * 0.6, height: size.height * 0.45)
            .position(x: size.width * 0.9, y: size.height * 0.95)
          Ellipse().fill(Color(.displayP3, red: 0.30, green: 0.40, blue: 1.0).opacity(0.14))
            .frame(width: size.width * 0.55, height: size.height * 0.4)
            .position(x: size.width * 0.8, y: size.height * 0.05)
        }
        .blur(radius: 90)
      }
    }
    .ignoresSafeArea()
    .drawingGroup()
  }
}

private struct EmptyMap: View {
  let settling: Bool
  let status: String

  var body: some View {
    VStack(spacing: 14) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable()
        .frame(width: 96, height: 96)
        .shadow(color: Aurora.magenta.opacity(0.5), radius: 30)
      Text(settling ? "GraphSettlingTitle" : "GraphEmptyTitle")
        .font(.title3.weight(.semibold))
      if settling {
        ProgressView().controlSize(.small)
      }
      Text(status)
        .font(.callout)
        .foregroundStyle(.white.opacity(0.6))
        .multilineTextAlignment(.center)
        .frame(maxWidth: 360)
    }
    .allowsHitTesting(false)
  }
}

/// Glass buttons where available; the bordered styles otherwise.
private struct GlassButton: ViewModifier {
  func body(content: Content) -> some View {
    if #available(macOS 26.0, *) {
      content.buttonStyle(.glass)
    } else {
      content.buttonStyle(.bordered)
    }
  }
}

private struct ProminentGlassButton: ViewModifier {
  func body(content: Content) -> some View {
    if #available(macOS 26.0, *) {
      content.buttonStyle(.glassProminent).tint(Aurora.violet)
    } else {
      content.buttonStyle(.borderedProminent).tint(Aurora.violet)
    }
  }
}
