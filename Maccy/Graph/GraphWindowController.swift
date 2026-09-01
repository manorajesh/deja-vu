import AppKit
import SwiftUI

/// Hosts the graph in a normal, resizable window.
///
/// Deliberately not the popup. The popup is a keyboard-first list that appears and vanishes;
/// the map is something you sit with, pan around and come back to, so it gets a real window
/// that remembers its size.
@MainActor
final class GraphWindowController: NSWindowController, NSWindowDelegate {
  convenience init() {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 720),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.title = NSLocalizedString("GraphWindowTitle", comment: "")
    window.titlebarAppearsTransparent = false
    window.isReleasedWhenClosed = false
    window.setFrameAutosaveName("DejaVuGraphWindow")
    window.contentView = NSHostingView(rootView: GraphView())
    self.init(window: window)
    window.delegate = self
  }

  func show() {
    // The app is an LSUIElement agent, so it has to activate itself explicitly or the
    // window opens behind whatever the user was doing.
    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    window?.center()
    showWindow(nil)
    window?.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    // Back to an agent, so the app leaves the Dock and the menu bar behaves as before.
    NSApp.setActivationPolicy(.accessory)
  }
}
