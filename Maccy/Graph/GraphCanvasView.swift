import AppKit
import SwiftUI

/// The map itself: a plain node-and-link graph. Every clip is a small grey dot, every link
/// to a related clip a thin line, all in the system's own colours, so it looks at home in
/// light and dark mode alike.
///
/// Pointing at a clip lights it, its links and the clips at their other ends in the accent
/// colour and fades everything else back, which is the whole of the interaction model:
/// "what is this, and what is it connected to".
///
/// A SwiftUI `Canvas`. Dots and lines are batched into a handful of paths, one fill or
/// stroke per style, which keeps several thousand nodes at frame rate. The timeline that
/// drives redraws is paused unless something is actually animating.
struct GraphCanvasView: View {
  @Bindable var model: GraphModel

  var body: some View {
    TimelineView(.animation(minimumInterval: nil, paused: !model.isAnimating)) { timeline in
      Canvas(opaque: false, rendersAsynchronously: false) { context, size in
        #if DEBUG
        let started = CFAbsoluteTimeGetCurrent()
        draw(in: &context, size: size)
        FrameStats.record(CFAbsoluteTimeGetCurrent() - started, nodes: model.nodes.count)
        #else
        draw(in: &context, size: size)
        #endif
      }
      .onChange(of: timeline.date) { _, now in
        model.step(to: now)
      }
    }
    .overlay {
      GraphEventView(model: model)
    }
    .background {
      GeometryReader { geometry in
        Color.clear
          .onAppear { model.viewSize = geometry.size }
          .onChange(of: geometry.size) { _, size in model.viewSize = size }
      }
    }
    .accessibilityElement()
    .accessibilityLabel(Text("GraphAccessibilityLabel"))
    .accessibilityValue(Text(model.status))
  }

  // MARK: - Drawing

  private static let node = Color(nsColor: .secondaryLabelColor)
  private static let link = Color(nsColor: .labelColor)

  private func draw(in context: inout GraphicsContext, size: CGSize) {
    let nodes = model.nodes
    guard !nodes.isEmpty else { return }

    let visible = CGRect(origin: .zero, size: size).insetBy(dx: -20, dy: -20)
    let searching = !model.matchedIDs.isEmpty || !model.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty
    let adjacency = model.adjacency.count == nodes.count ? model.adjacency : []

    // Project once; every pass below reuses it.
    var screen = [CGPoint](repeating: .zero, count: nodes.count)
    for index in nodes.indices {
      screen[index] = model.toScreen(nodes[index].position)
    }

    // The clip being pointed at, or failing that the selected one, and its links.
    let selectedIndex = model.selectedID.flatMap { id in nodes.firstIndex { $0.id == id } }
    let hoveredIndex = model.hoveredID.flatMap { id in nodes.firstIndex { $0.id == id } }
    let focus = hoveredIndex ?? selectedIndex
    var lit = Set<Int>()
    if let focus {
      lit.insert(focus)
      if !adjacency.isEmpty { lit.formUnion(adjacency[focus]) }
    }
    let fading = focus != nil || searching

    // Dots grow gently with zoom, and with how linked a clip is, as in any graph of notes;
    // never wider than the room the layout gives each clip.
    let zoom = model.zoom
    let mapArea = model.worldBounds.width * model.worldBounds.height * model.scale * model.scale
    let room = (mapArea * 0.07 / Double(max(nodes.count, 1))).squareRoot()
    // The most linked dot is about 1.4 times the base, so cap the base well under half the
    // spacing: neighbouring dots should touch at most, never merge into a blob.
    let base = max(1.4, min(2.6 * pow(zoom, 0.5), room * 0.27, 7))
    func radius(_ index: Int) -> CGFloat {
      let degree = adjacency.isEmpty ? 0 : adjacency[index].count
      return base * (1 + 0.12 * CGFloat(min(degree, 12)).squareRoot())
    }

    // Links: one stroke for the quiet ones, one for the lit ones.
    let lineWidth = min(max(0.5 * pow(zoom, 0.3), 0.5), 1.2)
    var quiet = Path()
    var bright = Path()
    for (a, b) in model.links where adjacency.count == nodes.count {
      let from = screen[a]
      let to = screen[b]
      guard visible.contains(from) || visible.contains(to) else { continue }
      if let focus, a == focus || b == focus {
        bright.move(to: from)
        bright.addLine(to: to)
      } else {
        quiet.move(to: from)
        quiet.addLine(to: to)
      }
    }
    context.stroke(quiet, with: .color(Self.link.opacity(fading ? 0.05 : 0.14)), lineWidth: lineWidth)
    context.stroke(bright, with: .color(.accentColor.opacity(0.85)), lineWidth: lineWidth * 1.6)

    // Dots: grey, faded grey, or accent.
    var plain = Path()
    var faded = Path()
    var accent = Path()
    for index in nodes.indices {
      let point = screen[index]
      guard visible.contains(point) else { continue }
      let r = radius(index)
      let rect = CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)
      let isMatch = searching && model.matchedIDs.contains(nodes[index].id)
      if index == focus || isMatch || index == selectedIndex {
        accent.addEllipse(in: rect)
      } else if lit.contains(index) || !fading {
        plain.addEllipse(in: rect)
      } else {
        faded.addEllipse(in: rect)
      }
    }
    context.fill(faded, with: .color(Self.node.opacity(0.3)))
    context.fill(plain, with: .color(Self.node))
    context.fill(accent, with: .color(.accentColor))

    if let selectedIndex {
      let point = screen[selectedIndex]
      let ring = radius(selectedIndex) + 3.5
      context.stroke(Path(ellipseIn: CGRect(x: point.x - ring, y: point.y - ring, width: ring * 2, height: ring * 2)),
                     with: .color(.accentColor), lineWidth: 1.5)
    }

    drawLabels(in: &context, nodes: nodes, screen: screen, lit: lit, focus: focus, radius: radius)
    drawTimeLandmarks(in: &context)

    if let query = model.queryPosition {
      drawQueryMarker(in: &context, at: model.toScreen(query))
    }
  }

  /// Titles under the dots, fading in as you zoom, plus always the clip being pointed at and
  /// those linked to it. Placed greedily from the centre out, so no two overlap.
  private func drawLabels(in context: inout GraphicsContext, nodes: [GraphModel.Node], screen: [CGPoint],
                          lit: Set<Int>, focus: Int?, radius: (Int) -> CGFloat) {
    let zoomFade = min(max((model.zoom - 2.6) / 1.6, 0), 1)
    // Not while moving: laying out text is the most expensive thing on the canvas.
    if model.isAnimating && lit.isEmpty { return }
    let clear = model.unobstructedRect
    let centre = CGPoint(x: clear.midX, y: clear.midY)
    let searching = !model.matchedIDs.isEmpty

    var candidates: [(index: Int, priority: CGFloat)] = []
    for index in lit where clear.contains(screen[index]) {
      // The focus first, then its links.
      candidates.append((index, index == focus ? -2 : -1))
    }
    // While a clip is in focus only it and its links are named, as nothing else is in play.
    if zoomFade > 0 && !model.isAnimating && focus == nil {
      var rest: [(index: Int, priority: CGFloat)] = []
      for index in nodes.indices where !lit.contains(index) {
        let point = screen[index]
        guard clear.contains(point), !nodes[index].title.isEmpty else { continue }
        if searching && !model.matchedIDs.contains(nodes[index].id) { continue }
        rest.append((index, hypot(point.x - centre.x, point.y - centre.y)))
      }
      rest.sort { $0.priority < $1.priority }
      candidates += rest.prefix(400)
    }

    var placed: [CGRect] = []
    let limit = lit.count + min(28, Int(6 * model.zoom))
    for candidate in candidates where placed.count < limit {
      let node = nodes[candidate.index]
      let title = node.title.trimmingCharacters(in: .whitespacesAndNewlines)
      let emphasised = lit.contains(candidate.index)
      let resolved = context.resolve(
        Text(title.isEmpty ? String(localized: "GraphUntitled") : title.shortened(to: 36))
          .font(.system(size: 11, weight: candidate.index == focus ? .semibold : .regular))
          .foregroundStyle(emphasised ? Color.primary : Color.secondary)
      )
      let size = resolved.measure(in: CGSize(width: 220, height: 16))
      let point = screen[candidate.index]
      let rect = CGRect(x: point.x - size.width / 2, y: point.y + radius(candidate.index) + 3,
                        width: size.width, height: size.height)
      guard clear.contains(rect),
            !placed.contains(where: { $0.insetBy(dx: -3, dy: -1).intersects(rect) }) else { continue }
      placed.append(rect)
      var label = context
      // A halo in the background colour keeps text legible where it crosses dots and links.
      label.addFilter(.shadow(color: Color(nsColor: .textBackgroundColor), radius: 2))
      label.opacity = emphasised ? 1 : zoomFade
      label.draw(resolved, in: rect)
    }
  }

  /// In Time mode, dates along the spiral, so its arms read as a calendar.
  private func drawTimeLandmarks(in context: inout GraphicsContext) {
    guard model.mode == .time, !model.isAnimating else { return }
    for landmark in model.timeLandmarks {
      let point = model.toScreen(landmark.position)
      guard model.unobstructedRect.insetBy(dx: 30, dy: 20).contains(point) else { continue }
      let label = context.resolve(
        Text(landmark.label).font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
      )
      context.draw(label, at: CGPoint(x: point.x, y: point.y - 12), anchor: .bottom)
    }
  }

  /// Where the query itself lands: an accent ring with a caption.
  private func drawQueryMarker(in context: inout GraphicsContext, at point: CGPoint) {
    let radius = 7.0
    context.stroke(Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)),
                   with: .color(.accentColor), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2.5]))
    let label = context.resolve(
      Text("GraphQueryMarker").font(.system(size: 11, weight: .medium)).foregroundStyle(Color.accentColor)
    )
    context.draw(label, at: CGPoint(x: point.x, y: point.y + radius + 4), anchor: .top)
  }
}

/// Mouse, trackpad and keyboard for the map, in AppKit, because SwiftUI on macOS has no
/// scroll-wheel events and no hover location precise enough to hit-test a few-pixel splat.
struct GraphEventView: NSViewRepresentable {
  let model: GraphModel

  func makeNSView(context: Context) -> EventView {
    let view = EventView()
    view.model = model
    return view
  }

  func updateNSView(_ view: EventView, context: Context) {
    view.model = model
  }

  @MainActor
  final class EventView: NSView {
    weak var model: GraphModel?
    private var dragOrigin: NSPoint?
    private var lastDrag: NSPoint?
    private var dragged = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      trackingAreas.forEach(removeTrackingArea)
      addTrackingArea(NSTrackingArea(
        rect: bounds,
        options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
        owner: self
      ))
    }

    private func location(_ event: NSEvent) -> CGPoint {
      convert(event.locationInWindow, from: nil)
    }

    override func mouseMoved(with event: NSEvent) {
      guard let model else { return }
      let hit = model.node(near: location(event))
      if model.hoveredID != hit?.id { model.hoveredID = hit?.id }
      (hit == nil ? NSCursor.arrow : NSCursor.pointingHand).set()
    }

    override func mouseExited(with event: NSEvent) {
      model?.hoveredID = nil
      NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
      window?.makeFirstResponder(self)
      dragOrigin = location(event)
      lastDrag = dragOrigin
      dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
      guard let model, let origin = dragOrigin, let last = lastDrag else { return }
      let point = location(event)
      if !dragged, hypot(point.x - origin.x, point.y - origin.y) < 3 { return }
      if !dragged { NSCursor.closedHand.set() }
      dragged = true
      model.pan(by: CGSize(width: point.x - last.x, height: point.y - last.y))
      lastDrag = point
    }

    override func mouseUp(with event: NSEvent) {
      defer {
        dragOrigin = nil
        lastDrag = nil
        if dragged { NSCursor.arrow.set() }
      }
      guard let model, !dragged else { return }
      let point = location(event)
      let hit = model.node(near: point)
      if event.clickCount >= 2 {
        if let hit {
          model.selectedID = hit.id
          model.focus(on: hit.id)
        } else {
          model.zoom(by: 2, at: point)
        }
        return
      }
      model.selectedID = hit?.id
    }

    override func scrollWheel(with event: NSEvent) {
      guard let model else { return }
      // A trackpad scrolls the map; a mouse wheel, or ⌘ with anything, zooms it — the same
      // split Maps and Figma make, because both are what a hand expects from that device.
      if event.hasPreciseScrollingDeltas && !event.modifierFlags.contains(.command) {
        model.pan(by: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
      } else {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.01 : event.scrollingDeltaY * 0.08
        model.zoom(by: exp(delta), at: location(event))
      }
    }

    override func magnify(with event: NSEvent) {
      model?.zoom(by: 1 + event.magnification, at: location(event))
    }

    override func smartMagnify(with event: NSEvent) {
      guard let model else { return }
      if model.zoom > 1.5 {
        model.fit()
      } else {
        model.zoom(by: 3, at: location(event))
      }
    }

    override func keyDown(with event: NSEvent) {
      guard let model else { return super.keyDown(with: event) }
      switch event.keyCode {
      case 53: // escape
        if model.selectedID != nil {
          model.selectedID = nil
        } else if !model.searchQuery.isEmpty {
          model.searchQuery = ""
        } else {
          window?.performClose(nil)
        }
      case 36, 76: // return
        model.copySelection()
      default:
        super.keyDown(with: event)
      }
    }
  }
}

#if DEBUG
/// Draw-time statistics for the map, written to the app's temporary directory so a
/// script can check for dropped frames without attaching Instruments.
@MainActor
enum FrameStats {
  private static var samples: [Double] = []

  static func record(_ seconds: Double, nodes: Int) {
    samples.append(seconds * 1_000)
    guard samples.count >= 60 else { return }
    let sorted = samples.sorted()
    let line = String(format: "nodes=%d frames=%d mean=%.2fms p95=%.2fms max=%.2fms\n",
                      nodes, sorted.count, sorted.reduce(0, +) / Double(sorted.count),
                      sorted[Int(Double(sorted.count) * 0.95)], sorted.last ?? 0)
    samples.removeAll()
    note(line)
  }

  nonisolated static func note(_ line: String) {
    let line = line.hasSuffix("\n") ? line : line + "\n"
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dejavu-frames.log")
    if let handle = try? FileHandle(forWritingTo: url) {
      handle.seekToEndOfFile()
      handle.write(Data(line.utf8))
      try? handle.close()
    } else {
      try? Data(line.utf8).write(to: url)
    }
  }
}
#endif
