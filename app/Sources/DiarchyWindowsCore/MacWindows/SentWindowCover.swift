import CoreGraphics
import Foundation

/// Where the card over a sent window belongs. macOS moves and orders windows of others without telling, so this is asked
/// again and again.
public struct SentWindowCover: Sendable {
    public struct Place: Equatable, Sendable {
        public var frame: CGRect
        /// What the card lies directly on: the sent window, or a sheet or child window over it.
        public var over: CGWindowID
        /// Over all normal windows instead, and over the copies that a window manager shows.
        public var floats: Bool
        /// The card is there already.
        public var inOrder: Bool

        public init(frame: CGRect, over: CGWindowID, floats: Bool, inOrder: Bool) {
            self.frame = frame
            self.over = over
            self.floats = floats
            self.inOrder = inOrder
        }
    }

    private static let raising: TimeInterval = 0.5
    /// A connection that comes back within this time does not flash the window.
    private static let patience: TimeInterval = 3

    private var raisedAt: TimeInterval?
    private var lostAt: TimeInterval?

    public init() {}

    /// Input from the Host is about to bring the window to the front.
    public mutating func hostRaises(now: TimeInterval) {
        raisedAt = now
    }

    public mutating func host(shows: Bool, now: TimeInterval) {
        lostAt = shows ? nil : lostAt ?? now
    }

    /// `above`: the windows in front of the sent one, front to back. `nil`: no card, because the window is not on the
    /// screen, or because the Host is gone and the window is to be used here.
    public func place(
        card: CGWindowID, window: WindowRecord?, attached: [WindowRecord], above: [WindowRecord], now: TimeInterval
    ) -> Place? {
        guard let window, window.onscreen, lostAt.map({ now - $0 < Self.patience }) ?? true else { return nil }
        let order = above.map(\.id)
        // Menus stay over the card: they are on a level of their own.
        let over = attached.first { $0.layer == window.layer && order.contains($0.id) }?.id ?? window.id
        let raising = raisedAt.map { now - $0 < Self.raising } ?? false
        // HyprMac covers a floating window's place with a live picture of it while a tile is in front.
        let known = Set(attached.map(\.id) + [card])
        let copied = above.contains {
            $0.layer > window.layer && $0.alpha > 0 && $0.frame == window.frame && !known.contains($0.id)
        }
        let floats = raising || copied
        let under = order.firstIndex(of: card).map { order[($0 + 1)...].first ?? window.id }
        return Place(frame: window.frame, over: over, floats: floats, inOrder: floats ? under != nil : under == over)
    }
}
