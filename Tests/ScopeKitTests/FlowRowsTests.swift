import CoreGraphics
import Testing
@testable import ScopeCore

@Suite("FlowRows")
struct FlowRowsTests {
    private func item(_ width: CGFloat, _ height: CGFloat = 18, minimum: CGFloat? = nil) -> FlowRows.Item {
        FlowRows.Item(size: CGSize(width: width, height: height), minimum: minimum)
    }

    private func arrange(_ items: [FlowRows.Item], width: CGFloat, centered: Bool = false) -> FlowRows.Arrangement {
        FlowRows.arrange(items, width: width, spacing: 6, lineSpacing: 4, centered: centered)
    }

    @Test("One line while everything fits, to the point")
    func oneLine() {
        let result = arrange([item(100), item(50), item(40)], width: 202)
        #expect(result.frames.map(\.minX) == [0, 106, 162])
        #expect(result.frames.allSatisfy { $0.minY == 0 })
        #expect(result.size == CGSize(width: 202, height: 18))
    }

    @Test("What does not fit moves to the next line whole")
    func wraps() {
        let result = arrange([item(100), item(50), item(40)], width: 201)
        #expect(result.frames[2] == CGRect(x: 0, y: 22, width: 40, height: 18))
        #expect(result.size == CGSize(width: 156, height: 40))
    }

    @Test("An item with a minimum shrinks into the rest of its line")
    func shrinks() {
        let result = arrange([item(100), item(300, minimum: 60), item(40)], width: 200)
        #expect(result.frames[1] == CGRect(x: 106, y: 0, width: 94, height: 18))
        #expect(result.frames[2].minY == 22)
    }

    @Test("Below its minimum it wraps, and is then held to the row")
    func wrapsBelowMinimum() {
        let result = arrange([item(150), item(300, minimum: 60)], width: 200)
        #expect(result.frames[1] == CGRect(x: 0, y: 22, width: 200, height: 18))
    }

    @Test("Nothing is wider than the row at any inspector width")
    func neverOverflows() {
        let items = [item(178), item(400, minimum: 60), item(0, 0), item(96), item(47), item(104), item(600)]
        for width in stride(from: CGFloat(120), through: 520, by: 1) {
            let result = arrange(items, width: width)
            #expect(result.frames.allSatisfy { $0.minX >= 0 && $0.maxX <= width })
            #expect(result.size.width <= width)
        }
    }

    @Test("Items of a line share its centre")
    func centresVertically() {
        let result = arrange([item(50, 12), item(50, 18)], width: 200)
        #expect(result.frames.map(\.minY) == [3, 0])
    }

    @Test("An empty item takes no gap")
    func skipsEmpty() {
        let result = arrange([item(50), item(0, 0), item(50)], width: 200)
        #expect(result.frames[2].minX == 56)
    }

    @Test("Centred lines, an unbounded width, and nothing at all")
    func edges() {
        #expect(arrange([item(100)], width: 200, centered: true).frames[0].minX == 50)
        #expect(arrange([item(100), item(500)], width: .infinity).size == CGSize(width: 606, height: 18))
        #expect(arrange([], width: 200).size == .zero)
    }
}
