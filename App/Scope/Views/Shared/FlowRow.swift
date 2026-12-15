import SwiftUI
import ScopeCore

/// Children laid out left to right, wrapping to the next line when the width runs out (`FlowRows`): never squeezed,
/// never wider than the row. One marked `flowMinimum` shrinks before it wraps.
struct FlowRow: Layout {
    var spacing: CGFloat = 6
    /// Between two lines; `spacing` when not given.
    var lineSpacing: CGFloat?
    /// Each row centred in the width rather than flush left: for a row of buttons under a centred heading.
    var centered = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let size = arrange(subviews, width: width).size
        return CGSize(width: width.isFinite ? width : size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(subviews, width: bounds.width).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> FlowRows.Arrangement {
        FlowRows.arrange(subviews.map { FlowRows.Item(size: $0.sizeThatFits(.unspecified), minimum: $0[FlowMinimum.self]) },
                         width: width, spacing: spacing, lineSpacing: lineSpacing ?? spacing, centered: centered)
    }
}

private struct FlowMinimum: LayoutValueKey {
    static let defaultValue: CGFloat? = nil
}

extension View {
    /// In a `FlowRow`: the text may be truncated down to `width` to stay on its line.
    func flowMinimum(_ width: CGFloat) -> some View { layoutValue(key: FlowMinimum.self, value: width) }

    /// Secondary detail in a row that can run out of width: drawn once everything else in the stack has its room,
    /// and then whole or not at all — half an age (`· r…`) says nothing. With a `minimum`, it may be truncated down
    /// to that. `priority` orders several of them in one stack: the lowest goes first.
    func hiddenWhenCramped(minimum: CGFloat? = nil, priority: Double = -1) -> some View {
        ViewThatFits(in: .horizontal) {
            if let minimum {
                frame(minWidth: minimum, idealWidth: minimum, alignment: .leading)
            } else {
                fixedSize()
            }
            Color.clear.frame(width: 0, height: 0)
        }
        .layoutPriority(priority)
    }
}
