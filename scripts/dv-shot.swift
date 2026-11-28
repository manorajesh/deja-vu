// Captures déjà-vu's own windows (only those) to PNGs, via screencapture -l.
//   swift scripts/dv-shot.swift <output-prefix>
import CoreGraphics
import Foundation
let prefix = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/dv"
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
var n = 0
for info in list where ["DejaVu", "déjà-vu"].contains((info[kCGWindowOwnerName as String] as? String) ?? "") {
  guard let id = info[kCGWindowNumber as String] as? Int,
        let bounds = info[kCGWindowBounds as String] as? [String: Double],
        (bounds["Width"] ?? 0) > 60, (bounds["Height"] ?? 0) > 60 else { continue }
  let path = "\(prefix)-\(n).png"
  let task = Process()
  task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
  task.arguments = ["-x", "-o", "-l", String(id), path]
  try? task.run(); task.waitUntilExit()
  print(path, Int(bounds["Width"] ?? 0), Int(bounds["Height"] ?? 0), info[kCGWindowLayer as String] ?? "")
  n += 1
}
