import CoreGraphics
import Foundation

/// One entry of `CGWindowListCopyWindowInfo`.
public struct WindowRecord: Equatable, Sendable {
    public var id: CGWindowID
    public var pid: pid_t
    public var app: String
    /// Empty without the Screen Recording permission.
    public var title: String
    public var layer: Int
    public var alpha: Double
    public var frame: CGRect
    /// Its owner allows no program to read it.
    public var protected: Bool
    public var onscreen: Bool

    public init?(_ entry: [String: Any]) {
        guard let id = entry[kCGWindowNumber as String] as? Int, let pid = entry[kCGWindowOwnerPID as String] as? Int,
            let layer = entry[kCGWindowLayer as String] as? Int,
            let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
            let frame = CGRect(dictionaryRepresentation: bounds)
        else { return nil }
        self.id = CGWindowID(id)
        self.pid = pid_t(pid)
        self.layer = layer
        self.frame = frame
        app = entry[kCGWindowOwnerName as String] as? String ?? ""
        title = entry[kCGWindowName as String] as? String ?? ""
        alpha = entry[kCGWindowAlpha as String] as? Double ?? 1
        protected = entry[kCGWindowSharingState as String] as? Int == 0
        onscreen = entry[kCGWindowIsOnscreen as String] as? Bool ?? false
    }
}

/// What kind of application owns a window.
public struct WindowOwner: Equatable, Sendable {
    public enum Policy: Sendable { case regular, accessory, background }

    public var bundleID: String
    public var policy: Policy

    public init(bundleID: String, policy: Policy) {
        self.bundleID = bundleID
        self.policy = policy
    }
}

public enum MacWindowRules {
    /// The windows a person would call windows, in the order given. Menus, the Dock, the wallpaper, the notch and menu bar
    /// tools are on other layers, overlays are invisible, tiny or protected, and tools without a Dock icon only count with a
    /// window that has a title.
    /// `canRecord`: this program has the Screen Recording permission. Without it macOS calls every window protected.
    public static func windows(
        _ records: [WindowRecord], ownPID: pid_t, canRecord: Bool, owner: (pid_t) -> WindowOwner?
    ) -> [MacWindow] {
        records.compactMap { record in
            guard record.layer == 0, record.alpha > 0, !(canRecord && record.protected), record.pid != ownPID,
                record.frame.width >= 100, record.frame.height >= 50,
                let owner = owner(record.pid), owner.policy != .background,
                owner.policy == .regular || !record.title.isEmpty,
                !owner.bundleID.hasPrefix("dev.sebastiangmz.diarchy")
            else { return nil }
            return MacWindow(
                id: record.id, pid: record.pid, app: record.app, bundleID: owner.bundleID, title: record.title,
                frame: record.frame, terminal: terminals.contains(owner.bundleID), sent: false)
        }
    }

    /// The level of open menus.
    public static let menuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))

    /// The open menus over a window, front to back. macOS ties a menu to a panel, but not to an ordinary window.
    public static func menus(_ records: [WindowRecord], of pid: pid_t, on frame: CGRect) -> [WindowRecord] {
        records.filter { $0.pid == pid && $0.layer == menuLayer && $0.alpha > 0 && $0.frame.intersects(frame) }
    }

    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty",
        "com.github.wez.wezterm", "dev.warp.Warp-Stable", "co.zeit.hyper", "org.tabby", "com.raphaelamorim.rio",
        "dev.herdr.app",
    ]
}
