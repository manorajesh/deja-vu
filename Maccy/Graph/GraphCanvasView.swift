import AppKit
import SwiftUI

/// The map itself: every clip a soft gaussian splat of light, blended additively, so dense
/// regions of memory glow and lone clips are faint motes.
///
/// A SwiftUI `Canvas` drawing pre-rendered sprites. Each splat is one image draw — no
/// per-node gradients, paths or filters — which keeps several thousand nodes at frame rate.
/// The timeline that drives redraws is paused unless something is actually animating.
struct GraphCanvasView: View {
  @Bindable var model: GraphModel

  var body: some View {
    TimelineView(.animation(minimumInterval: nil, paused: !model.isAnimating)) { timeline in
      Canvas(opaque: false, colorMode: .nonLinear, rendersAsynchronously: false) { context, size in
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

  private func draw(in context: inout GraphicsContext, size: CGSize) {
    let nodes = model.nodes
    guard !nodes.isEmpty else { return }

    let sprites = SplatSprites.shared.resolved(in: context)
    let visible = CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -60)
    let searching = !model.matchedIDs.isEmpty || !model.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty
    let selectedID = model.selectedID
    let hoveredID = model.hoveredID
    let neighbours = Set(model.neighbourIDs)

    // Project once; every pass below reuses it.
    var screen = [CGPoint](repeating: .zero, count: nodes.count)
    var onScreen = 0
    for index in nodes.indices {
      let point = model.toScreen(nodes[index].position)
      screen[index] = point
      if visible.contains(point) { onScreen += 1 }
    }

    // Splat size grows gently with zoom; brightness falls with crowding, so a dense map
    // reads as nebulae rather than a white-out and a sparse one is not too dim to see.
    let zoom = model.zoom
    let core = min(max(3.6 * pow(zoom, 0.6), 2.8), 18)
    let crowding = min(max((300 / Double(max(onScreen, 1))).squareRoot(), 0.3), 0.9)
    // A splat should be about as wide as the room its clip has. The separation pass gives
    // each clip roughly equal room, so that room — in screen points — sets the ceiling: a
    // dense archive draws fine points that resolve into clouds, and zooming in grows them.
    let mapArea = model.worldBounds.width * model.worldBounds.height * model.scale * model.scale
    let room = (mapArea * 0.07 / Double(max(nodes.count, 1))).squareRoot()
    let ceiling = max(3.0, room * 1.5)
    let baseExtent = min(core * 4.4, ceiling)
    let baseOpacity = baseExtent < core * 4.4 ? 0.6 : 0.5 * crowding
    // Matches get their own crowding: forty highlighted clips in one cluster must still
    // read as forty points, not one white flare.
    var visibleMatches = 0
    if searching {
      for index in nodes.indices where model.matchedIDs.contains(nodes[index].id) && visible.contains(screen[index]) {
        visibleMatches += 1
      }
    }
    let matchCrowding = min(max((40 / Double(max(visibleMatches, 1))).squareRoot(), 0.4), 1)

    // Constellation lines from the selection to its nearest neighbours, under the light.
    if let selectedID, let selectedIndex = nodes.firstIndex(where: { $0.id == selectedID }) {
      let origin = screen[selectedIndex]
      for (index, node) in nodes.enumerated() where neighbours.contains(node.id) {
        var line = Path()
        line.move(to: origin)
        line.addLine(to: screen[index])
        context.stroke(
          line,
          with: .linearGradient(
            Gradient(colors: [.white.opacity(0.55), .white.opacity(0.08)]),
            startPoint: origin, endPoint: screen[index]
          ),
          lineWidth: 1
        )
      }
    }

    var glow = context
    glow.blendMode = .plusLighter
    for index in nodes.indices {
      let point = screen[index]
      guard visible.contains(point) else { continue }
      let node = nodes[index]
      let isMatch = model.matchedIDs.contains(node.id)
      var opacity = baseOpacity
      var extent = baseExtent
      if searching {
        opacity = isMatch ? 0.9 * matchCrowding : 0.06
        if isMatch { extent *= 1.15 }
      }
      if node.id == selectedID || node.id == hoveredID || neighbours.contains(node.id) {
        opacity = 1
        extent *= 1.25
      }
      glow.opacity = opacity
      glow.draw(sprites[node.colour], in: CGRect(x: point.x - extent, y: point.y - extent,
                                                 width: extent * 2, height: extent * 2))
      // Images carry a small bright point at their centre: findable at a glance when
      // zoomed in, invisible noise on the overview.
      if node.hasImage, zoom > 1.6 {
        glow.opacity = opacity * 0.9
        glow.fill(Path(ellipseIn: CGRect(x: point.x - 1.6, y: point.y - 1.6, width: 3.2, height: 3.2)),
                  with: .color(.white))
      }
    }

    drawLabels(in: &context, nodes: nodes, screen: screen, visible: visible)
    drawTimeLandmarks(in: &context, visible: visible)

    // Selection and hover: a crisp ring around the splat, the one hard edge on the map.
    for (id, width) in [(hoveredID, 1.0), (selectedID, 1.6)] {
      guard let id, let index = nodes.firstIndex(where: { $0.id == id }) else { continue }
      let point = screen[index]
      let radius = core * 1.9
      context.stroke(Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)),
                     with: .color(.white.opacity(id == selectedID ? 0.95 : 0.6)), lineWidth: width)
      context.fill(Path(ellipseIn: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)), with: .color(.white))
    }

    if let query = model.queryPosition {
      drawQueryMarker(in: &context, at: model.toScreen(query))
    }
  }

  /// Titles appear as you zoom in: none on the overview, then the clips nearest the centre
  /// of attention, placed greedily so no two labels overlap.
  private func drawLabels(in context: inout GraphicsContext, nodes: [GraphModel.Node], screen: [CGPoint], visible: CGRect) {
    // Not while moving: laying out text is the most expensive thing on the canvas, and
    // labels are unreadable mid-glide anyway.
    guard model.zoom > 2.6, !model.isAnimating else { return }
    let centre = CGPoint(x: visible.midX, y: visible.midY)
    let searching = !model.matchedIDs.isEmpty
    var candidates: [(index: Int, priority: CGFloat)] = []
    for index in nodes.indices {
      let point = screen[index]
      guard visible.insetBy(dx: 60, dy: 60).contains(point), !nodes[index].title.isEmpty else { continue }
      if searching && !model.matchedIDs.contains(nodes[index].id) { continue }
      candidates.append((index, hypot(point.x - centre.x, point.y - centre.y)))
    }
    candidates.sort { $0.priority < $1.priority }

    // Text stays in the open part of the map: labels showing through the glass of the
    // search bar, the timeline or the detail card read as clutter, not as depth.
    let clear = model.unobstructedRect
    var placed: [CGRect] = []
    let limit = min(32, Int(9 * model.zoom))
    for candidate in candidates.prefix(400) where placed.count < limit {
      let node = nodes[candidate.index]
      let text = Text(node.title.trimmingCharacters(in: .whitespacesAndNewlines).shortened(to: 42))
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.white.opacity(0.78))
      let resolved = context.resolve(text)
      let size = resolved.measure(in: CGSize(width: 260, height: 20))
      let point = screen[candidate.index]
      let rect = CGRect(x: point.x + 10, y: point.y - size.height / 2, width: size.width, height: size.height)
      guard clear.contains(rect),
            !placed.contains(where: { $0.insetBy(dx: -4, dy: -2).intersects(rect) }) else { continue }
      placed.append(rect)
      context.draw(resolved, in: rect)
    }
  }

  /// In Time mode, faint dates along the spiral, so its arms read as a calendar.
  private func drawTimeLandmarks(in context: inout GraphicsContext, visible: CGRect) {
    guard model.mode == .time, !model.isAnimating else { return }
    for landmark in model.timeLandmarks {
      let point = model.toScreen(landmark.position)
      guard model.unobstructedRect.insetBy(dx: 30, dy: 20).contains(point) else { continue }
      let text = context.resolve(
        Text(landmark.label).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.45))
      )
      context.draw(text, at: CGPoint(x: point.x, y: point.y - 16), anchor: .bottom)
    }
  }

  private func drawQueryMarker(in context: inout GraphicsContext, at point: CGPoint) {
    let side = 8.0
    var diamond = Path()
    diamond.move(to: CGPoint(x: point.x, y: point.y - side))
    diamond.addLine(to: CGPoint(x: point.x + side, y: point.y))
    diamond.addLine(to: CGPoint(x: point.x, y: point.y + side))
    diamond.addLine(to: CGPoint(x: point.x - side, y: point.y))
    diamond.closeSubpath()

    var glow = context
    glow.blendMode = .plusLighter
    glow.opacity = 0.9
    let sprite = SplatSprites.shared.resolved(in: context)[GraphPalette.neutral]
    glow.draw(sprite, in: CGRect(x: point.x - 30, y: point.y - 30, width: 60, height: 60))
    context.stroke(diamond, with: .color(.white), lineWidth: 1.5)

    let label = context.resolve(
      Text("GraphQueryMarker").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
    )
    context.draw(label, at: CGPoint(x: point.x, y: point.y + side + 10), anchor: .top)
  }
}

/// Gaussian light sprites, one per palette colour, rendered once.
@MainActor
final class SplatSprites {
  static let shared = SplatSprites()
  private let images: [NSImage]

  private init() {
    let colours = (0...GraphPalette.neutral).map(GraphPalette.colour)
    images = colours.map(Self.splat)
  }

  func resolved(in context: GraphicsContext) -> [GraphicsContext.ResolvedImage] {
    images.map { context.resolve(Image(nsImage: $0)) }
  }

  /// A radial falloff close to a true gaussian, with a small hot core: what a point of light
  /// looks like slightly out of focus.
  private static func splat(_ colour: NSColor) -> NSImage {
    let size = 96.0
    return NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
      guard let context = NSGraphicsContext.current?.cgContext,
            let rgb = colour.usingColorSpace(.displayP3) else { return false }
      let stops: [(CGFloat, CGFloat, CGFloat)] = [
        // (radius, alpha, whiteness)
        (0.00, 1.00, 0.35), (0.08, 0.80, 0.12), (0.25, 0.48, 0.0),
        (0.45, 0.20, 0.0), (0.70, 0.05, 0.0), (1.00, 0.0, 0.0)
      ]
      let colours = stops.map { stop -> CGColor in
        let white = stop.2
        return CGColor(
          colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!,
          components: [
            rgb.redComponent + (1 - rgb.redComponent) * white,
            rgb.greenComponent + (1 - rgb.greenComponent) * white,
            rgb.blueComponent + (1 - rgb.blueComponent) * white,
            stop.1
          ]
        )!
      }
      guard let gradient = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.displayP3),
        colors: colours as CFArray,
        locations: stops.map(\.0)
      ) else { return false }
      let centre = CGPoint(x: rect.midX, y: rect.midY)
      context.drawRadialGradient(gradient, startCenter: centre, startRadius: 0, endCenter: centre,
                                 endRadius: size / 2, options: [])
      return true
    }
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
