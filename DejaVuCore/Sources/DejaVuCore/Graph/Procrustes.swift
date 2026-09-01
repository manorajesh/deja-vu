import Foundation

/// Aligns a fresh layout onto the previous one.
///
/// A force layout is only defined up to rotation, reflection, scale and translation: run it
/// twice and the same structure can come out mirrored or spun ninety degrees. That is
/// invisible in a paper figure and fatal here, because the entire premise is that the user
/// builds a spatial memory of their own history. If the map turns over between launches,
/// there is nothing to remember.
///
/// So after every relayout the new coordinates are fitted back onto the old ones by the
/// similarity transform that minimises total squared displacement. Real structural change
/// still moves things — that is information — but the map as a whole drifts instead of
/// teleporting.
public enum Procrustes {
  public struct Transform: Sendable, Equatable {
    public var rotation: Double
    public var scale: Double
    public var translationX: Double
    public var translationY: Double

    public static let identity = Transform(rotation: 0, scale: 1, translationX: 0, translationY: 0)

    public func apply(to point: LayoutPoint) -> LayoutPoint {
      let cosine = cos(rotation)
      let sine = sin(rotation)
      return LayoutPoint(
        x: scale * (point.x * cosine - point.y * sine) + translationX,
        y: scale * (point.x * sine + point.y * cosine) + translationY
      )
    }
  }

  /// Finds the rotation, uniform scale and translation carrying `source` onto `target`,
  /// using only the ids present in both.
  ///
  /// Solved in closed form rather than by SVD: in two dimensions the optimal rotation is a
  /// single `atan2` over the cross- and dot-product sums, which is exact, has no
  /// dependency, and cannot fail to converge.
  public static func fit(source: [Int64: LayoutPoint], target: [Int64: LayoutPoint]) -> Transform {
    let sharedIDs = Array(Set(source.keys).intersection(target.keys))
    // Two points fix a rotation and scale, but the fit is meaningless until there are
    // enough of them to average out ordinary movement.
    guard sharedIDs.count >= 3 else { return .identity }

    var sourceCentroid = LayoutPoint(x: 0, y: 0)
    var targetCentroid = LayoutPoint(x: 0, y: 0)
    for id in sharedIDs {
      sourceCentroid.x += source[id]!.x
      sourceCentroid.y += source[id]!.y
      targetCentroid.x += target[id]!.x
      targetCentroid.y += target[id]!.y
    }
    let count = Double(sharedIDs.count)
    sourceCentroid.x /= count
    sourceCentroid.y /= count
    targetCentroid.x /= count
    targetCentroid.y /= count

    var dotSum = 0.0     // Σ (s · t)
    var crossSum = 0.0   // Σ (s × t)
    var sourceNorm = 0.0
    for id in sharedIDs {
      let sx = source[id]!.x - sourceCentroid.x
      let sy = source[id]!.y - sourceCentroid.y
      let tx = target[id]!.x - targetCentroid.x
      let ty = target[id]!.y - targetCentroid.y
      dotSum += sx * tx + sy * ty
      crossSum += sx * ty - sy * tx
      sourceNorm += sx * sx + sy * sy
    }

    guard sourceNorm > .ulpOfOne else { return .identity }
    let rotation = atan2(crossSum, dotSum)
    // Magnitude of the fitted complex number, divided by the source's spread.
    let scale = (dotSum * cos(rotation) + crossSum * sin(rotation)) / sourceNorm
    let safeScale = scale.isFinite && scale > .ulpOfOne ? scale : 1.0

    let cosine = cos(rotation)
    let sine = sin(rotation)
    let rotatedX = safeScale * (sourceCentroid.x * cosine - sourceCentroid.y * sine)
    let rotatedY = safeScale * (sourceCentroid.x * sine + sourceCentroid.y * cosine)

    return Transform(
      rotation: rotation,
      scale: safeScale,
      translationX: targetCentroid.x - rotatedX,
      translationY: targetCentroid.y - rotatedY
    )
  }

  /// Fits `layout` onto `previous` and returns the aligned coordinates.
  public static func align(_ layout: [Int64: LayoutPoint], to previous: [Int64: LayoutPoint]) -> [Int64: LayoutPoint] {
    guard !previous.isEmpty else { return layout }
    let transform = fit(source: layout, target: previous)
    return layout.mapValues(transform.apply(to:))
  }
}
