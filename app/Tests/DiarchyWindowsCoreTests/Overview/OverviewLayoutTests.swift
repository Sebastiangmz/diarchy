import CoreGraphics
import DiarchyWindowsCore
import Testing

struct OverviewLayoutTests {
    /// The room for cards of one computer on a 13 inch MacBook Air, and of both there and on a 1440 by 900 screen.
    private static let half = CGSize(width: 680, height: 760)
    private static let both = CGRect(x: 0, y: 0, width: 1438, height: 828)
    private static let smaller = CGRect(x: 0, y: 0, width: 1408, height: 780)

    private func height(of grid: OverviewLayout.Grid, count: Int) -> CGFloat {
        let rows = CGFloat((count + grid.columns - 1) / grid.columns)
        return rows * grid.card.height + (rows - 1) * OverviewLayout.spacing
    }

    @Test(arguments: [CGSize(width: 680, height: 760), CGSize(width: 1400, height: 760), CGSize(width: 340, height: 380)])
    func cardsScrollOnlyWhenTheyWouldGetNarrowerThan160Points(size: CGSize) {
        for count in 1...60 {
            let grid = OverviewLayout.grid(count: count, in: size)
            let wide = CGFloat(grid.columns) * grid.card.width + CGFloat(grid.columns - 1) * OverviewLayout.spacing
            #expect(grid.card.width >= 160 && wide <= size.width, "\(count) in \(size)")
            if grid.scrolls {
                let narrowest = OverviewLayout.cardSize(width: 160)
                let step = 160 + OverviewLayout.spacing
                for columns in 1...count where CGFloat(columns) * step - OverviewLayout.spacing <= size.width {
                    let smallest = OverviewLayout.Grid(columns: columns, card: narrowest, scrolls: false)
                    #expect(height(of: smallest, count: count) > size.height, "\(count) fits in \(columns) columns of \(size)")
                }
            } else {
                #expect(height(of: grid, count: count) <= size.height, "\(count) in \(size)")
            }
        }
    }

    @Test(arguments: [Side.left, .right], [both, smaller])
    func fortyWindowsFitWithoutScrolling(side: Side, bounds: CGRect) {
        for count in 1...40 {
            let layout = OverviewLayout(bounds: bounds, hostSide: side, hostCount: count / 2, macCount: count - count / 2)
            #expect(!layout.host.grid.scrolls && !layout.mac.grid.scrolls, "\(count) windows")
        }
    }

    @Test func theCrowdedComputerGetsMoreRoom() {
        let layout = OverviewLayout(bounds: Self.both, hostSide: .right, hostCount: 28, macCount: 4)
        #expect(!layout.host.grid.scrolls && !layout.mac.grid.scrolls)
        #expect(layout.host.frame.width > layout.mac.frame.width)
        let even = OverviewLayout(bounds: Self.both, hostSide: .right, hostCount: 3, macCount: 3)
        #expect(even.host.frame.width == even.mac.frame.width)
    }

    @Test(arguments: [Side.right, .top])
    func aComputerThatMustScrollGetsMoreRoomNotLess(side: Side) {
        let layout = OverviewLayout(bounds: Self.both, hostSide: side, hostCount: 90, macCount: 3)
        #expect(layout.host.grid.scrolls && !layout.mac.grid.scrolls)
        let host = layout.host.frame.size
        let mac = layout.mac.frame.size
        #expect(host.width * host.height > 1.3 * mac.width * mac.height)
    }

    @Test func fewWindowsDoNotGrowWithoutLimit() {
        #expect(OverviewLayout.grid(count: 1, in: Self.half).card.width == OverviewLayout.maxCardWidth)
    }

    @Test(arguments: Side.allCases)
    func theHostAreaIsOnTheSideWhereItsScreenIs(side: Side) {
        let layout = OverviewLayout(bounds: Self.both, hostSide: side, hostCount: 4, macCount: 9)
        let host = layout.host.frame
        let mac = layout.mac.frame
        switch side {
        case .left: #expect(host.maxX < mac.minX)
        case .right: #expect(mac.maxX < host.minX)
        case .top: #expect(host.maxY < mac.minY)
        case .bottom: #expect(mac.maxY < host.minY)
        }
        #expect(Self.both.contains(host) && Self.both.contains(mac))
        #expect(layout.host.frame.contains(layout.host.content) && layout.mac.frame.contains(layout.mac.content))
    }
}
