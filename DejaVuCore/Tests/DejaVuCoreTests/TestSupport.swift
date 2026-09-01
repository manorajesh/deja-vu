import Foundation
@testable import DejaVuCore

/// A scratch directory that cleans itself up, so tests never share a database file.
final class TempDirectory {
  let url: URL

  init(_ function: String = #function) {
    url = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("dejavu-tests")
      .appendingPathComponent("\(function)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  deinit { try? FileManager.default.removeItem(at: url) }

  func path(_ name: String) -> String { url.appendingPathComponent(name).path }
}

let testKey = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 & 0xff &* 7 &+ 3) })
let otherKey = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 & 0xff &* 11 &+ 1) })
