import AppKit
import DejaVuCore
import SwiftUI

/// The map.
///
/// A SwiftUI `Canvas` rather than Metal or an embedded web view: with viewport culling and a
/// capped node count it draws a few thousand nodes comfortably, and it costs no dependency
/// and no bridging. Reach for something heavier only if profiling actually demands it.
struct GraphView: View {
  @State private var model = GraphModel()
  @State private var hoveredID: Int64?
  @State private var dragAnchor: CGSize = .zero

  var body: some View {
    HSplitView {
      VStack(spacing: 0) {
        toolbar
        Divider()
        canvas
        Divider()
        dateSlider
      }
      .frame(minWidth: 480)

      if let selected = model.selected {
        detailPanel(selected)
          .frame(minWidth: 260, idealWidth: 320, maxWidth: 460)
      }
    }
    .frame(minWidth: 720, minHeight: 480)
    .onAppear { model.load() }
  }

  // MARK: - Toolbar

  private var toolbar: some View {
    HStack(spacing: 10) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(.secondary)
      TextField("Search everything you have ever copied", text: $model.searchQuery)
        .textFieldStyle(.plain)

      if !model.matchedIDs.isEmpty {
        Text("\(model.matchedIDs.count) matches")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Button {
        model.zoom = 1
        model.pan = .zero
      } label: {
        Image(systemName: "arrow.up.left.and.down.right.magnifyingglass")
      }
      .buttonStyle(.borderless)
      .help("Reset the view")

      Button { model.load() } label: { Image(systemName: "arrow.clockwise") }
        .buttonStyle(.borderless)
        .help("Reload from the archive")
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
  }

  // MARK: - Canvas

  private var canvas: some View {
    GeometryReader { geometry in
      Canvas { context, size in
        draw(in: &context, size: size)
      }
      .background(Color(nsColor: .textBackgroundColor))
      .gesture(
        DragGesture()
          .onChanged { value in
            model.pan = CGSize(
              width: dragAnchor.width + value.translation.width,
              height: dragAnchor.height + value.translation.height
            )
          }
          .onEnded { _ in dragAnchor = model.pan }
      )
      .gesture(
        MagnifyGesture()
          .onChanged { value in model.zoom = min(max(value.magnification, 0.2), 12) }
      )
      .onTapGesture { location in
        model.selectedID = nearestNode(to: location, in: geometry.size)?.id
      }
      .overlay(alignment: .bottomLeading) {
        Text(model.status)
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(8)
      }
    }
  }

  /// World coordinates → view coordinates.
  private func transform(for size: CGSize) -> (scale: Double, offset: CGSize) {
    let bounds = model.worldBounds
    // Fit the whole map, then apply the user's zoom and pan on top.
    let scale = min(size.width / bounds.width, size.height / bounds.height) * model.zoom
    let centreX = bounds.midX * scale
    let centreY = bounds.midY * scale
    return (
      scale,
      CGSize(
        width: size.width / 2 - centreX + model.pan.width,
        height: size.height / 2 - centreY + model.pan.height
      )
    )
  }

  private func project(_ point: CGPoint, size: CGSize) -> CGPoint {
    let (scale, offset) = transform(for: size)
    return CGPoint(x: point.x * scale + offset.width, y: point.y * scale + offset.height)
  }

  private func draw(in context: inout GraphicsContext, size: CGSize) {
    let visible = CGRect(origin: .zero, size: size).insetBy(dx: -40, dy: -40)
    let searching = !model.matchedIDs.isEmpty || !model.searchQuery.isEmpty
    let radius = max(2.0, 3.5 * min(model.zoom, 3))

    for node in model.nodes {
      let point = project(node.position, size: size)
      // Viewport culling: at a few thousand nodes most of the map is off-screen at any
      // useful zoom, and drawing it is pure waste.
      guard visible.contains(point) else { continue }

      let isMatch = model.matchedIDs.contains(node.id)
      let isSelected = model.selectedID == node.id
      // Non-matches are dimmed toward the background, never removed: the point of a map is
      // seeing where a result sits among everything else.
      let opacity = searching ? (isMatch ? 1.0 : 0.12) : 0.85

      let colour = Color(hue: GraphModel.hue(for: node.app), saturation: 0.55, brightness: 0.85)
      let rect = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
      context.fill(Path(ellipseIn: rect), with: .color(colour.opacity(opacity)))

      if node.hasImage {
        context.stroke(Path(ellipseIn: rect.insetBy(dx: -1.5, dy: -1.5)),
                       with: .color(colour.opacity(opacity * 0.7)), lineWidth: 1)
      }
      if isSelected {
        context.stroke(Path(ellipseIn: rect.insetBy(dx: -5, dy: -5)),
                       with: .color(Color.accentColor), lineWidth: 2)
      }
    }

    // The query's own position on the map.
    if let query = model.queryPosition {
      let point = project(query, size: size)
      let side = 9.0
      var marker = Path()
      marker.move(to: CGPoint(x: point.x, y: point.y - side))
      marker.addLine(to: CGPoint(x: point.x + side, y: point.y))
      marker.addLine(to: CGPoint(x: point.x, y: point.y + side))
      marker.addLine(to: CGPoint(x: point.x - side, y: point.y))
      marker.closeSubpath()
      context.fill(marker, with: .color(.accentColor))
      context.stroke(marker, with: .color(Color(nsColor: .textBackgroundColor)), lineWidth: 1.5)
      context.draw(
        Text("your search").font(.caption2).foregroundColor(.accentColor),
        at: CGPoint(x: point.x, y: point.y + side + 9)
      )
    }
  }

  private func nearestNode(to location: CGPoint, in size: CGSize) -> GraphModel.Node? {
    var best: (node: GraphModel.Node, distance: Double)?
    for node in model.nodes {
      let point = project(node.position, size: size)
      let distance = hypot(point.x - location.x, point.y - location.y)
      guard distance < 14 else { continue }
      if best == nil || distance < best!.distance { best = (node, Double(distance)) }
    }
    return best?.node
  }

  // MARK: - Date range

  private var dateSlider: some View {
    VStack(spacing: 4) {
      HStack {
        Text(label(for: model.visibleDateRange?.lowerBound))
          .font(.caption).foregroundStyle(.secondary)
        Spacer()
        // Search composes with the range rather than resetting it.
        Text("Date range").font(.caption).foregroundStyle(.tertiary)
        Spacer()
        Text(label(for: model.visibleDateRange?.upperBound))
          .font(.caption).foregroundStyle(.secondary)
      }
      HStack(spacing: 8) {
        Slider(value: $model.rangeStart, in: 0...1) { editing in if !editing { model.load() } }
        Slider(value: $model.rangeEnd, in: 0...1) { editing in if !editing { model.load() } }
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
  }

  private static func applicationName(for bundleIdentifier: String) -> String {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
      return bundleIdentifier
    }
    return NSWorkspace.shared.applicationName(url: url)
  }

  private func label(for date: Date?) -> String {
    guard let date else { return "—" }
    return date.formatted(date: .abbreviated, time: .shortened)
  }

  // MARK: - Detail

  private func detailPanel(_ clip: GraphModel.SelectedClip) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        Text(clip.title)
          .font(.headline)
          .textSelection(.enabled)

        if let image = clip.image {
          Image(nsImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(maxHeight: 220)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }

        if let text = clip.text, !text.isEmpty {
          Text(text.shortened(to: 4_000))
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)
        }

        Divider()

        LabeledContent("Copied") { Text(clip.timestamp.formatted(date: .long, time: .standard)) }
        LabeledContent("Times") { Text("\(clip.copyCount)") }
        if let app = clip.app {
          LabeledContent("From") { Text(Self.applicationName(for: app)) }
        }

        Button("Copy to clipboard") { model.copySelectionToPasteboard() }
          .buttonStyle(.borderedProminent)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(14)
    }
  }
}
