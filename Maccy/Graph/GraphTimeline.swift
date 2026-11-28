import SwiftUI

/// The date range, as one control: a histogram of how much was copied when, with a window
/// over it that can be dragged by either edge or by its middle.
///
/// Two independent sliders made "show me March" a fiddly two-step; a window over the
/// activity itself answers "when was I busy" and "show me then" in the same gesture.
struct GraphTimeline: View {
  @Bindable var model: GraphModel

  @State private var dragStartRange: (Double, Double)?
  @State private var dragKind: DragKind?

  private enum DragKind { case start, end, window, new }

  private let barHeight: CGFloat = 34
  private let handleWidth: CGFloat = 10

  var body: some View {
    VStack(spacing: 6) {
      HStack(alignment: .firstTextBaseline) {
        Text(label(for: model.visibleDateRange?.lowerBound))
        Spacer()
        Text(model.status)
          .foregroundStyle(.white.opacity(0.55))
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer()
        Text(label(for: model.visibleDateRange?.upperBound))
      }
      .font(.system(size: 11, weight: .medium).monospacedDigit())
      .foregroundStyle(.white.opacity(0.8))

      GeometryReader { geometry in
        let width = geometry.size.width
        ZStack(alignment: .leading) {
          histogram(width: width)
          selection(width: width)
        }
        .contentShape(Rectangle())
        .gesture(dragGesture(width: width))
        .onTapGesture(count: 2) {
          model.rangeStart = 0
          model.rangeEnd = 1
          model.load(keepViewport: false)
        }
      }
      .frame(height: barHeight)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .glassSurface(RoundedRectangle(cornerRadius: 20, style: .continuous))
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

  private func histogram(width: CGFloat) -> some View {
    Canvas { context, size in
      let buckets = model.histogram
      guard !buckets.isEmpty else { return }
      let peak = Double(buckets.max() ?? 1)
      let barWidth = size.width / CGFloat(buckets.count)
      for (index, count) in buckets.enumerated() where count > 0 {
        // Square-root scale: one busy day should not flatten every other bar to nothing.
        let height = max(2, size.height * CGFloat((Double(count) / max(peak, 1)).squareRoot()))
        let fraction = (Double(index) + 0.5) / Double(buckets.count)
        let inside = fraction >= model.rangeStart && fraction <= model.rangeEnd
        let rect = CGRect(x: CGFloat(index) * barWidth + barWidth * 0.18, y: size.height - height,
                          width: barWidth * 0.64, height: height)
        context.fill(
          Path(roundedRect: rect, cornerRadius: min(barWidth * 0.3, 2)),
          with: inside
            ? .linearGradient(Gradient(colors: [Aurora.blush, Aurora.violet]),
                              startPoint: CGPoint(x: 0, y: rect.minY), endPoint: CGPoint(x: 0, y: size.height))
            : .color(.white.opacity(0.16))
        )
      }
    }
  }

  private func selection(width: CGFloat) -> some View {
    let start = CGFloat(model.rangeStart) * width
    let end = CGFloat(model.rangeEnd) * width
    return ZStack(alignment: .leading) {
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(.white.opacity(model.isRangeLimited ? 0.06 : 0))
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .stroke(.white.opacity(model.isRangeLimited ? 0.35 : 0.12), lineWidth: 1)
        )
        .frame(width: max(end - start, 2))
        .offset(x: start)
      handle.offset(x: start - handleWidth / 2)
      handle.offset(x: end - handleWidth / 2)
    }
    .frame(maxHeight: .infinity)
    .allowsHitTesting(false)
  }

  private var handle: some View {
    Capsule()
      .fill(.white.opacity(0.9))
      .frame(width: 4, height: barHeight * 0.55)
      .frame(width: handleWidth)
      .shadow(color: .black.opacity(0.4), radius: 2)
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
