import SwiftUI

/// The date range, as one control: a histogram of how much was copied when, with a window
/// over it that can be dragged by either edge or by its middle. Search hits show on it as
/// accent ticks, so *when* something was copied is visible alongside *where* it sits.
struct GraphTimeline: View {
  @Bindable var model: GraphModel

  @State private var dragStartRange: (Double, Double)?
  @State private var dragKind: DragKind?

  private enum DragKind { case start, end, window, new }

  private let bandHeight: CGFloat = 28
  private let handleWidth: CGFloat = 10

  var body: some View {
    VStack(spacing: 5) {
      GeometryReader { geometry in
        let width = geometry.size.width
        band
          .contentShape(Rectangle())
          .gesture(dragGesture(width: width))
          .onTapGesture(count: 2) {
            model.rangeStart = 0
            model.rangeEnd = 1
            model.load(keepViewport: false)
          }
      }
      .frame(height: bandHeight)

      HStack(alignment: .firstTextBaseline) {
        Text(label(for: model.visibleDateRange?.lowerBound))
        Spacer()
        Group {
          if model.isSearching {
            ProgressView().controlSize(.mini)
          } else if !model.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            Text(String(format: String(localized: "GraphMatchCount"), model.matchedIDs.count))
          } else {
            Text(model.status)
          }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        Spacer()
        Text(label(for: model.visibleDateRange?.upperBound))
      }
      .font(.caption.monospacedDigit())
      .foregroundStyle(.secondary)
    }
    .padding(.horizontal, 14)
    .padding(.top, 9)
    .padding(.bottom, 7)
    .background(.bar)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text("GraphTimelineLabel"))
    .accessibilityValue(Text("\(label(for: model.visibleDateRange?.lowerBound)) – \(label(for: model.visibleDateRange?.upperBound))"))
    .accessibilityAdjustableAction { direction in
      // Arrow keys under VoiceOver widen or narrow the window from its start.
      let step = 0.05
      switch direction {
      case .increment: model.rangeStart = max(0, model.rangeStart - step)
      case .decrement: model.rangeStart = min(model.rangeEnd - 0.01, model.rangeStart + step)
      @unknown default: break
      }
      model.load(keepViewport: true)
    }
  }

  /// Fractions of the full date range at which search hits fall, one per pixel column.
  private func matchLines(width: CGFloat) -> [CGFloat] {
    guard !model.matchedIDs.isEmpty, let full = model.fullDateRange else { return [] }
    let span = full.upperBound.timeIntervalSince(full.lowerBound)
    guard span > 0 else { return [] }
    var columns = Set<Int>()
    for node in model.nodes where model.matchedIDs.contains(node.id) {
      let fraction = node.timestamp.timeIntervalSince(full.lowerBound) / span
      columns.insert(Int((fraction * Double(width)).rounded()))
    }
    return columns.sorted().map { CGFloat($0) }
  }

  private var band: some View {
    Canvas { context, size in
      let buckets = model.histogram
      guard !buckets.isEmpty else { return }
      let peak = max(Double(buckets.max() ?? 1), 1)
      let width = size.width / CGFloat(buckets.count)
      var inside = Path()
      var outside = Path()
      for (index, count) in buckets.enumerated() where count > 0 {
        // Square-root scale: one busy day should not flatten every other bar to nothing.
        let height = max(2, size.height * CGFloat((Double(count) / peak).squareRoot()))
        let rect = CGRect(x: CGFloat(index) * width + width * 0.15, y: size.height - height,
                          width: width * 0.7, height: height)
        let fraction = (Double(index) + 0.5) / Double(buckets.count)
        let isInside = fraction >= model.rangeStart && fraction <= model.rangeEnd
        (isInside ? { inside.addRoundedRect(in: rect, cornerSize: CGSize(width: 1.5, height: 1.5)) }
                  : { outside.addRoundedRect(in: rect, cornerSize: CGSize(width: 1.5, height: 1.5)) })()
      }
      context.fill(outside, with: .color(.secondary.opacity(0.25)))
      context.fill(inside, with: .color(.secondary.opacity(model.isRangeLimited ? 0.9 : 0.6)))

      var ticks = Path()
      for x in matchLines(width: size.width) {
        ticks.move(to: CGPoint(x: x, y: 0))
        ticks.addLine(to: CGPoint(x: x, y: size.height))
      }
      context.stroke(ticks, with: .color(.accentColor.opacity(0.9)), lineWidth: 1)

      if model.isRangeLimited {
        let start = CGFloat(model.rangeStart) * size.width
        let end = CGFloat(model.rangeEnd) * size.width
        let window = Path(roundedRect: CGRect(x: start, y: 0.5, width: max(end - start, 2), height: size.height - 1),
                          cornerRadius: 4)
        context.fill(window, with: .color(.accentColor.opacity(0.1)))
        context.stroke(window, with: .color(.accentColor), lineWidth: 1.5)
      }
    }
  }

  private func dragGesture(width: CGFloat) -> some Gesture {
    DragGesture(minimumDistance: 1)
      .onChanged { value in
        let startFraction = Double(value.startLocation.x / width)
        let delta = Double(value.translation.width / width)
        if dragKind == nil {
          dragStartRange = (model.rangeStart, model.rangeEnd)
          let grab = Double(handleWidth * 1.5 / width)
          if abs(startFraction - model.rangeStart) < grab {
            dragKind = .start
          } else if abs(startFraction - model.rangeEnd) < grab {
            dragKind = .end
          } else if startFraction > model.rangeStart && startFraction < model.rangeEnd && model.isRangeLimited {
            dragKind = .window
          } else {
            dragKind = .new
          }
        }
        guard let (originalStart, originalEnd) = dragStartRange else { return }
        let minimumSpan = 0.01
        switch dragKind {
        case .start:
          model.rangeStart = min(max(0, originalStart + delta), model.rangeEnd - minimumSpan)
        case .end:
          model.rangeEnd = max(min(1, originalEnd + delta), model.rangeStart + minimumSpan)
        case .window:
          let span = originalEnd - originalStart
          let newStart = min(max(0, originalStart + delta), 1 - span)
          model.rangeStart = newStart
          model.rangeEnd = newStart + span
        case .new:
          // Dragging across empty track draws a new window.
          let current = min(max(0, startFraction + delta), 1)
          let low = min(startFraction, current)
          let high = max(startFraction, current)
          if high - low >= minimumSpan {
            model.rangeStart = max(0, low)
            model.rangeEnd = min(1, high)
          }
        case nil:
          break
        }
      }
      .onEnded { _ in
        dragKind = nil
        dragStartRange = nil
        model.load(keepViewport: true)
      }
  }

  private func label(for date: Date?) -> String {
    guard let date else { return "—" }
    let calendar = Calendar.current
    if calendar.isDateInToday(date) {
      return date.formatted(date: .omitted, time: .shortened)
    }
    let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: Date())
    return sameYear
      ? date.formatted(.dateTime.month(.abbreviated).day())
      : date.formatted(.dateTime.month(.abbreviated).day().year())
  }
}
