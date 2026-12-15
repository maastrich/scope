import CoreGraphics

/// Where the children of a wrapping row go, in a width that may be too small for them: each keeps its own size and
/// moves to the next line when the current one is full, so a count or a chip is never squeezed.
///
/// Two things give way instead. An item that declares a `minimum` (a branch name) shrinks into what is left of its
/// line rather than wrapping, as long as that much is left. And nothing is ever wider than the row: an item that
/// alone exceeds it gets the row's width and truncates. Here rather than in the app so the arithmetic is tested.
public enum FlowRows {
    public struct Item: Sendable, Equatable {
        public var size: CGSize
        /// The narrowest it may be drawn; `nil` for an item that is whole or on another line.
        public var minimum: CGFloat?

        public init(size: CGSize, minimum: CGFloat? = nil) {
            self.size = size
            self.minimum = minimum
        }
    }

    public struct Arrangement: Sendable, Equatable {
        /// One frame per item, in order, each centred on the height of its line.
        public var frames: [CGRect]
        /// What the lines take: the widest one, and their heights with the gaps between them.
        public var size: CGSize
    }

    /// - Parameter centered: each line centred in the width rather than flush left.
    public static func arrange(_ items: [Item], width: CGFloat, spacing: CGFloat, lineSpacing: CGFloat,
                               centered: Bool = false) -> Arrangement {
        var frames = [CGRect](repeating: .zero, count: items.count)
        var line: [Int] = []
        var x: CGFloat = 0, y: CGFloat = 0, widest: CGFloat = 0

        func closeLine() {
            guard let last = line.last else { return }
            let lineWidth = frames[last].maxX
            let height = line.map { frames[$0].height }.max() ?? 0
            let inset = centered && width.isFinite ? max(0, (width - lineWidth) / 2) : 0
            for index in line {
                frames[index].origin.x += inset
                frames[index].origin.y = y + (height - frames[index].height) / 2
            }
            widest = max(widest, lineWidth)
            y += height + lineSpacing
            x = 0
            line = []
        }

        for (index, item) in items.enumerated() {
            // An empty child (no additions, no deletions) takes no gap either.
            guard item.size.width > 0 else {
                frames[index] = CGRect(x: min(x, width), y: y, width: 0, height: 0)
                continue
            }
            var itemWidth = min(item.size.width, width)
            if !line.isEmpty, x + itemWidth > width {
                if let minimum = item.minimum, width - x >= minimum {
                    itemWidth = width - x
                } else {
                    closeLine()
                }
            }
            frames[index] = CGRect(x: x, y: y, width: itemWidth, height: item.size.height)
            line.append(index)
            x += itemWidth + spacing
        }
        closeLine()
        return Arrangement(frames: frames, size: CGSize(width: widest, height: max(0, y - lineSpacing)))
    }
}
