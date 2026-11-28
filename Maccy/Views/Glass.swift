import SwiftUI

extension View {
  /// Liquid Glass where the system has it, a translucent material with a hairline rim where
  /// it does not. One call site, so every floating surface in the app looks related.
  @ViewBuilder
  func glassSurface<S: Shape>(_ shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
    if #available(macOS 26.0, *) {
      self.glassEffect(Glass.regular.tint(tint).interactive(interactive), in: shape)
    } else {
      self
        .background(.ultraThinMaterial, in: shape)
        .overlay(shape.rim(Color.white.opacity(0.14), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
    }
  }
}

private extension Shape {
  /// A hairline outline that works for any shape, not only insettable ones.
  func rim(_ color: Color, lineWidth: CGFloat) -> some View {
    stroke(color, lineWidth: lineWidth)
  }
}

/// The app's signature gradient — indigo deepening to violet and a pink glow — as used by the
/// icon. Shared so the map's backdrop and the popup's accents agree.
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
