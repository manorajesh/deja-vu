import Foundation

/// Opens up clusters so every clip in them can be seen and clicked.
///
/// The force layout is right about *which* clips belong together and wrong, for display,
/// about how close: near-duplicates attract until they sit on the same pixel, so a cluster
/// of forty related clips draws as one dot. This pass pushes apart any two points closer
/// than a minimum spacing, a few rounds of collision relaxation, so a cluster becomes a
/// disc of distinct points while staying exactly where the layout put it.
///
/// Deterministic — no randomness at all, coincident points are split along an angle derived
/// from their index — so the same layout always displays the same way.
public enum LayoutSeparation {
  /// - Parameter fill: the fraction of the map's area the points' personal space should
  ///   cover. Spacing therefore shrinks as the archive grows, keeping the overview legible.
  public static func separate(_ points: [LayoutPoint], fill: Double = 0.07, iterations: Int = 14) -> [LayoutPoint] {
    guard points.count > 1 else { return points }
    var minX = Double.infinity, maxX = -Double.infinity, minY = Double.infinity, maxY = -Double.infinity
    for point in points {
      minX = Swift.min(minX, point.x); maxX = Swift.max(maxX, point.x)
      minY = Swift.min(minY, point.y); maxY = Swift.max(maxY, point.y)
    }
    let area = Swift.max((maxX - minX) * (maxY - minY), 1e-6)
    let spacing = (area * fill / Double(points.count)).squareRoot()
    guard spacing > 0, spacing.isFinite else { return points }

    var xs = points.map(\.x)
    var ys = points.map(\.y)
    let golden = Double.pi * (3 - 5.0.squareRoot())

    for _ in 0..<iterations {
      var grid: [Cell: [Int]] = [:]
      grid.reserveCapacity(points.count)
      for index in xs.indices {
        grid[Cell(x: Int((xs[index] / spacing).rounded(.down)), y: Int((ys[index] / spacing).rounded(.down))), default: []]
          .append(index)
      }
      var moved = false
      for index in xs.indices {
        let cx = Int((xs[index] / spacing).rounded(.down))
        let cy = Int((ys[index] / spacing).rounded(.down))
        for dx in -1...1 {
          for dy in -1...1 {
            guard let bucket = grid[Cell(x: cx + dx, y: cy + dy)] else { continue }
            for other in bucket where other > index {
              var ox = xs[other] - xs[index]
              var oy = ys[other] - ys[index]
              var distance = (ox * ox + oy * oy).squareRoot()
              guard distance < spacing else { continue }
              if distance < 1e-9 {
                let angle = Double(other) * golden
                ox = cos(angle)
                oy = sin(angle)
                distance = 1
              } else {
                ox /= distance
                oy /= distance
                distance = (xs[other] - xs[index]) * ox + (ys[other] - ys[index]) * oy
              }
              let push = (spacing - Swift.max(distance, 0)) / 2
              xs[index] -= ox * push
              ys[index] -= oy * push
              xs[other] += ox * push
              ys[other] += oy * push
              moved = true
            }
          }
        }
      }
      if !moved { break }
    }
    return xs.indices.map { LayoutPoint(x: xs[$0], y: ys[$0]) }
  }

  private struct Cell: Hashable {
    let x: Int
    let y: Int
  }
}
