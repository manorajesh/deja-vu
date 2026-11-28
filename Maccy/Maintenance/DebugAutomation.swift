#if DEBUG
import AppKit
import Foundation

/// Lets a script drive a *testing* instance of the app, for screenshots and smoke tests
/// without synthesising mouse events on a machine that is busy with other things.
///
/// Debug builds only, and only when launched with `enable-testing`. Commands arrive as
/// distributed notifications named `com.mano.dejavu.debug` with the command in `object`:
///
///   openGraph · closeGraph · openPopup · closePopup · search:<text> · select:first ·
///   select:match · deselect · mode:time · mode:meaning · zoom:<factor> · fit ·
///   range:<start>,<end> · similar · relayout
@MainActor
enum DebugAutomation {
  static func start() {
    guard AppDelegate.isTesting else { return }
    DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("com.mano.dejavu.debug"), object: nil, queue: .main
    ) { notification in
      let command = notification.object as? String ?? ""
      MainActor.assumeIsolated { handle(command) }
    }
  }

  static weak var graph: GraphModel?

  private static func handle(_ command: String) {
    let (verb, argument) = split(command)
    switch verb {
    case "openGraph": AppState.shared.openGraph()
    case "closeGraph": NSApp.windows.first { $0.frameAutosaveName == "DejaVuGraphWindow" }?.performClose(nil)
    case "openSettings":
      if argument.isEmpty {
        AppState.shared.openPreferences()
      } else {
        AppState.shared.openPreferences(paneNamed: argument)
      }
    case "openPopup": AppState.shared.popup.open(height: AppState.shared.popup.height)
    case "closePopup": AppState.shared.popup.close()
    case "search": graph?.searchQuery = argument
    case "deselect": graph?.selectedID = nil
    case "select":
      guard let graph else { return }
      let pool = argument == "match" ? graph.nodes.filter { graph.matchedIDs.contains($0.id) } : graph.nodes
      if let node = pool.first {
        graph.selectedID = node.id
        graph.focus(on: node.id)
      }
    case "mode": graph?.mode = argument == "time" ? .time : .meaning
    case "zoom": graph?.zoomStep(CGFloat(Double(argument) ?? 1))
    case "fit": graph?.fit()
    case "similar": graph?.showSimilar()
    case "range":
      let parts = argument.split(separator: ",").compactMap { Double($0) }
      guard parts.count == 2, let graph else { return }
      graph.rangeStart = parts[0]
      graph.rangeEnd = parts[1]
      graph.load(keepViewport: true)
    case "relayout": MaintenanceCoordinator.shared.clipAdded()
    default: break
    }
  }

  private static func split(_ command: String) -> (String, String) {
    guard let colon = command.firstIndex(of: ":") else { return (command, "") }
    return (String(command[..<colon]), String(command[command.index(after: colon)...]))
  }
}
#endif
