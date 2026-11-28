import Defaults
import KeyboardShortcuts
import SwiftUI

struct ListHeaderView: View {
  @FocusState.Binding var searchFocused: Bool
  @Binding var searchQuery: String

  @Environment(AppState.self) private var appState
  @Environment(\.scenePhase) private var scenePhase

  @Default(.showTitle) private var showTitle

  var body: some View {
    HStack {
      if showTitle {
        // The one splash of the app's own colour in the popup, kept to the title so the
        // list itself stays as quiet and system-native as upstream's.
        Text(verbatim: "déjà-vu")
          .fontWeight(.semibold)
          .foregroundStyle(LinearGradient(
            colors: [Color(.displayP3, red: 0.48, green: 0.40, blue: 0.95), Aurora.magenta],
            startPoint: .leading, endPoint: .trailing
          ))
          .padding(.leading, 5)
      }

      SearchFieldView(placeholder: "search_placeholder", query: $searchQuery)
        .focused($searchFocused)
        .frame(maxWidth: .infinity)
        .onChange(of: scenePhase) {
          if scenePhase == .background && !searchQuery.isEmpty {
            searchQuery = ""
          }
        }
        // Only reliable way to disable the cursor. allowsHitTesting() does not work
        .offset(y: appState.searchVisible ? 0 : -Popup.itemHeight)
    }
  }
}
