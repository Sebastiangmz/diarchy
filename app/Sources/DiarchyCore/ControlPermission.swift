import Foundation

/// Where macOS lets a program click and type in others. The page has had three names, and since 27.3 macOS asks nothing by
/// itself: the program only appears behind the page's + button.
public struct ControlPermission: Equatable, Sendable {
    /// The page's name in System Settings, Privacy & Security.
    public var page: String
    public var steps: String

    public static let current = ControlPermission(version: ProcessInfo.processInfo.operatingSystemVersion)

    public init(version: OperatingSystemVersion) {
        switch (version.majorVersion, version.minorVersion) {
        case (..<27, _): page = "Accessibility"
        case (27, ..<3): page = "Device Control and Data Access"
        default:
            page = "System & App Protection Override"
            steps = "Press + there, choose Diarchy under Recently Requested, then Bypass System Protections."
            return
        }
        steps = "Allow Diarchy there."
    }
}
