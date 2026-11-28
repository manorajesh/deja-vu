import SwiftUI

/// The app icon's gradient — indigo deepening to violet and a pink glow — shared with the
/// popup's title.
enum Aurora {
  static let indigo = Color(.displayP3, red: 0.071, green: 0.039, blue: 0.271)
  static let violet = Color(.displayP3, red: 0.416, green: 0.208, blue: 0.761)
  static let magenta = Color(.displayP3, red: 0.761, green: 0.369, blue: 0.827)
  static let blush = Color(.displayP3, red: 0.937, green: 0.651, blue: 0.910)
  static let night = Color(.displayP3, red: 0.027, green: 0.020, blue: 0.075)

  static let accent = LinearGradient(
    colors: [Color(.displayP3, red: 0.545, green: 0.608, blue: 1.0), magenta, blush],
    startPoint: .leading, endPoint: .trailing
  )
}
