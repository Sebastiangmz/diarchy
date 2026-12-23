import CoreGraphics

/// Where the two computers and their cards go in the overview. Coordinates grow to the right and downwards.
public struct OverviewLayout: Equatable, Sendable {
    /// One card size for all windows of a computer.
    public struct Grid: Equatable, Sendable {
        public var columns: Int
        public var card: CGSize
        public var scrolls: Bool

        public init(columns: Int, card: CGSize, scrolls: Bool) {
            self.columns = columns
            self.card = card
            self.scrolls = scrolls
        }
    }

    public struct Area: Equatable, Sendable {
        /// With the heading; a card dropped anywhere in it is passed to this computer.
        public var frame: CGRect
        /// Where the cards are.
        public var content: CGRect
        public var grid: Grid
    }

    public static let minCardWidth: CGFloat = 160
    public static let maxCardWidth: CGFloat = 340
    public static let spacing: CGFloat = 10
    /// The room under a card's picture for its title and application.
    public static let captionHeight: CGFloat = 36
    public static let pictureAspect: CGFloat = 1.6
    public static let headingHeight: CGFloat = 52
    public static let padding: CGFloat = 8
    /// Between the two computers: the edge that the pointer crosses.
    public static let seam: CGFloat = 16

    public var host: Area
    public var mac: Area

    public init(bounds: CGRect, hostSide: Side, hostCount: Int, macCount: Int) {
        let stacked = hostSide == .top || hostSide == .bottom
        let hostFirst = hostSide == .left || hostSide == .top
        let total = (stacked ? bounds.height : bounds.width) - Self.seam

        func areas(hostShare: CGFloat) -> (host: Area, mac: Area) {
            let hostLength = (total * hostShare).rounded()
            let firstLength = hostFirst ? hostLength : total - hostLength
            var first = bounds
            var second = bounds
            if stacked {
                first.size.height = firstLength
                second.origin.y += firstLength + Self.seam
                second.size.height = total - firstLength
            } else {
                first.size.width = firstLength
                second.origin.x += firstLength + Self.seam
                second.size.width = total - firstLength
            }
            return (
                Self.area(hostFirst ? first : second, count: hostCount),
                Self.area(hostFirst ? second : first, count: macCount))
        }

        // Halves, unless an uneven split does better.
        var best = areas(hostShare: 0.5)
        var bestScore = Self.score(best)
        for step in 1...30 {
            for share in [0.5 - CGFloat(step) / 100, 0.5 + CGFloat(step) / 100] {
                let candidate = areas(hostShare: share)
                let score = Self.score(candidate)
                if score.isBetter(than: bestScore) { (best, bestScore) = (candidate, score) }
            }
        }
        host = best.host
        mac = best.mac
    }

    /// What one split of the panel is worth, most important first.
    private struct Score {
        /// Computers whose windows are all in sight.
        var fitting = 0
        /// Cards in sight of the computers that have to scroll.
        var inSight = 0
        /// The narrowest cards of the computers that do not.
        var width = CGFloat.infinity

        func isBetter(than other: Score) -> Bool {
            if fitting != other.fitting { return fitting > other.fitting }
            if inSight != other.inSight { return inSight > other.inSight }
            // A tenth wider is worth leaving the halves for.
            return width > other.width * 1.1
        }
    }

    private static func score(_ areas: (host: Area, mac: Area)) -> Score {
        var score = Score()
        for area in [areas.host, areas.mac] {
            if area.grid.scrolls {
                let rows = (area.content.height + spacing) / (area.grid.card.height + spacing)
                score.inSight += area.grid.columns * Int(rows)
            } else {
                score.fitting += 1
                score.width = min(score.width, area.grid.card.width)
            }
        }
        return score
    }

    private static func area(_ frame: CGRect, count: Int) -> Area {
        let content = CGRect(
            x: frame.minX + padding, y: frame.minY + headingHeight,
            width: max(0, frame.width - 2 * padding), height: max(0, frame.height - headingHeight - padding))
        return Area(frame: frame, content: content, grid: grid(count: count, in: content.size))
    }

    public static func cardSize(width: CGFloat) -> CGSize {
        CGSize(width: width, height: (width / pictureAspect).rounded(.down) + captionHeight)
    }

    /// The largest cards with which all `count` windows are in sight; with cards at their narrowest and scrolling when
    /// there is no such size.
    public static func grid(count: Int, in size: CGSize) -> Grid {
        let count = max(count, 1)
        let mostColumns = max(1, Int((size.width + spacing) / (minCardWidth + spacing)))

        func width(columns: Int) -> CGFloat {
            min(maxCardWidth, (size.width - CGFloat(columns - 1) * spacing) / CGFloat(columns)).rounded(.down)
        }

        var best: Grid?
        for columns in 1...min(count, mostColumns) {
            let rows = (count + columns - 1) / columns
            let rowHeight = (size.height - CGFloat(rows - 1) * spacing) / CGFloat(rows)
            let fitting = min(width(columns: columns), ((rowHeight - captionHeight) * pictureAspect).rounded(.down))
            // `>=`: among equal sizes the one with more windows next to each other reads better.
            if fitting >= minCardWidth, fitting >= best?.card.width ?? 0 {
                best = Grid(columns: columns, card: cardSize(width: fitting), scrolls: false)
            }
        }
        if let best { return best }
        let columns = min(count, mostColumns)
        return Grid(columns: columns, card: cardSize(width: max(0, width(columns: columns))), scrolls: true)
    }
}
