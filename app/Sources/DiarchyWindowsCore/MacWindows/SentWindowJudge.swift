import Foundation

/// What the Mac can tell about a sent window that may have left the screen.
public struct WindowPresence: Equatable, Sendable {
    public var onscreen: Bool
    /// Whether its application still lists it among its windows; `nil` when the application did not answer.
    public var listedByApplication: Bool?
    public var minimized: Bool
    public var screenLocked: Bool

    public init(onscreen: Bool, listedByApplication: Bool?, minimized: Bool, screenLocked: Bool) {
        self.onscreen = onscreen
        self.listedByApplication = listedByApplication
        self.minimized = minimized
        self.screenLocked = screenLocked
    }
}

/// Decides when a sent window is gone. Many applications do not destroy a window that the user closes: it only leaves the
/// screen and the application's list of windows. That list holds the current Space only, so a change of Space explains a
/// window that left with it.
public struct SentWindowJudge: Sendable {
    public enum Verdict: String, Sendable { case closed, minimized }

    private var lastOnscreen: TimeInterval?
    private var spaceChange: TimeInterval?
    private var goneSince: TimeInterval?

    public init() {}

    public mutating func spaceChanged(now: TimeInterval) {
        spaceChange = now
    }

    public mutating func verdict(_ presence: WindowPresence, now: TimeInterval) -> Verdict? {
        if presence.minimized { return .minimized }
        if presence.onscreen { lastOnscreen = now }
        let onAnotherSpace = spaceChange.map { $0 >= (lastOnscreen ?? 0) - 0.5 } ?? false
        guard !presence.onscreen, !presence.screenLocked, !onAnotherSpace, presence.listedByApplication == false else {
            goneSince = nil
            return nil
        }
        // The change of Space and the window leaving the screen are reported in either order.
        let since = goneSince ?? now
        goneSince = since
        return now - since >= 0.5 ? .closed : nil
    }
}
