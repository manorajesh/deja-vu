import AppKit

extension Notification.Name {
  /// A copy made in another app was just recorded. Drives the menu bar icon's sweep.
  static let clipCaptured = Notification.Name("com.mano.dejavu.clipCaptured")
}

/// The menu bar icon, drawn rather than shipped as a bitmap.
///
/// A card on the left, crisp, and its echo trailing off to the right as a soft fade — the
/// app icon's blurry-memory motif reduced to something that reads at sixteen points. It is
/// a template image, so it follows the menu bar's light and dark rendering like any system
/// icon, and because it is drawn on demand it is sharp at every scale.
///
/// When a clip is captured the echo sweeps out from the card, briefly, as if the copy were
/// being committed to memory. Reduce Motion turns that into a plain static icon.
@MainActor
enum MenuBarEcho {
  static let size = NSSize(width: 22, height: 16)

  /// `trail` is how far the echo extends, 0…1; `glow` brightens the echo during capture.
  static func image(trail: CGFloat = 1, glow: CGFloat = 0) -> NSImage {
    let image = NSImage(size: size, flipped: false) { _ in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      let midY = size.height / 2
      let steps = 22
      // Many faint, slightly offset copies of the card blend into a smooth gaussian-like
      // falloff; at this size that is indistinguishable from a real blur and costs nothing.
      for step in stride(from: steps, through: 1, by: -1) {
        let fraction = CGFloat(step) / CGFloat(steps)
        let reach = fraction * trail
        guard reach > 0.01 else { continue }
        let alpha = (0.085 + glow * 0.05) * (1 - fraction * 0.72)
        context.setFillColor(NSColor.black.withAlphaComponent(alpha).cgColor)
        let spread = 1 + 0.18 * reach
        context.addPath(card(x: 2.5 + reach * 9.5, midY: midY, width: 8 - reach * 2,
                             left: 13.5 * spread * (1 - 0.12 * reach), right: 11 * spread * (1 - 0.12 * reach)))
        context.fillPath()
      }
      context.setFillColor(NSColor.black.cgColor)
      context.addPath(card(x: 2.5, midY: midY, width: 8, left: 13.5, right: 11))
      context.fillPath()
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "déjà-vu"
    return image
  }

  /// A rounded trapezoid: tall on the left, receding to the right, like the app icon's card.
  private static func card(x: CGFloat, midY: CGFloat, width: CGFloat, left: CGFloat, right: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let radius: CGFloat = 2.6
    path.move(to: CGPoint(x: x, y: midY))
    path.addArc(tangent1End: CGPoint(x: x, y: midY + left / 2),
                tangent2End: CGPoint(x: x + width, y: midY + right / 2), radius: radius)
    path.addArc(tangent1End: CGPoint(x: x + width, y: midY + right / 2),
                tangent2End: CGPoint(x: x + width, y: midY - right / 2), radius: radius * 0.7)
    path.addArc(tangent1End: CGPoint(x: x + width, y: midY - right / 2),
                tangent2End: CGPoint(x: x, y: midY - left / 2), radius: radius * 0.7)
    path.addArc(tangent1End: CGPoint(x: x, y: midY - left / 2),
                tangent2End: CGPoint(x: x, y: midY), radius: radius)
    path.closeSubpath()
    return path
  }

  private static var animation: Timer?

  /// Plays the capture sweep on `button`: the echo collapses into the card and flows back
  /// out, brighter, then settles. About half a second.
  static func playCapture(on button: NSStatusBarButton?) {
    guard let button else { return }
    guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
    animation?.invalidate()
    let start = Date()
    let duration: TimeInterval = 0.55
    animation = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { timer in
      MainActor.assumeIsolated {
        let t = min(Date().timeIntervalSince(start) / duration, 1)
        // Ease out: a quick collapse, a slower bloom back to rest.
        let eased = 1 - pow(1 - t, 3)
        let trail = t < 0.18 ? 1 - t / 0.18 * 0.85 : 0.15 + 0.85 * ((eased - 0.18) / 0.82).clamped
        let glow = sin(.pi * t)
        button.image = image(trail: trail, glow: glow)
        if t >= 1 {
          button.image = image()
          timer.invalidate()
        }
      }
    }
  }
}

private extension Double {
  var clamped: Double { Swift.min(Swift.max(self, 0), 1) }
}
