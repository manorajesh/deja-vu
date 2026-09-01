import Foundation

// Formerly a SwiftData `@Model`. It is now a plain class whose persistence lives in
// DejaVuCore's encrypted archive; the shape is unchanged so that every view, sorter and
// test that touches it kept working.
class HistoryItemContent: Hashable {
  var type: String = ""
  var value: Data?

  weak var item: HistoryItem?

  // Identity, not value: two representations with the same bytes are still two rows.
  static func == (lhs: HistoryItemContent, rhs: HistoryItemContent) -> Bool { lhs === rhs }

  func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

  init(type: String, value: Data? = nil) {
    self.type = type
    self.value = value
  }
}
