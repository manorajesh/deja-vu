import AppKit
import SwiftUI

/// Hosts the map in a normal, resizable window.
///
/// Deliberately not the popup. The popup is a keyboard-first list that appears and vanishes;
/// the map is something you sit with, pan around and come back to, so it gets a real window
/// that remembers its size. The title bar is transparent and the content runs underneath it,
/// so the map is edge to edge with only the traffic lights floating over it.
@MainActor
final class GraphWindowController: NSWindowController, NSWindowDelegate {
  convenience init() {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1_180, height: 780),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.title = NSLocalizedString("GraphWindowTitle", comment: "")
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isMovableByWindowBackground = false
    window.appearance = NSAppearance(named: .darkAqua)
    window.backgroundColor = NSColor(displayP3Red: 0.027, green: 0.020, blue: 0.075, alpha: 1)
    window.isReleasedWhenClosed = false
    window.minSize = NSSize(width: 760, height: 520)
    window.contentView = NSHostingView(rootView: GraphView())
    window.center()
    window.setFrameAutosaveName("DejaVuGraphWindow")
    self.init(window: window)
    window.delegate = self
  }

  func show() {
    // The app is an LSUIElement agent, so it has to activate itself explicitly or the
    // window opens behind whatever the user was doing.
    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    showWindow(nil)
    window?.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    // Back to an agent, unless another of our windows (settings, say) still needs the Dock.
    let others = NSApp.windows.filter { $0 !== window && $0.isVisible && $0.styleMask.contains(.titled) }
    if others.isEmpty {
      NSApp.setActivationPolicy(.accessory)
    }
  }
}
