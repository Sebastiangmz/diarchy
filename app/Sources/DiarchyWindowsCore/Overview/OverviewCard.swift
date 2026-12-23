import CoreGraphics
import DiarchyCore
import Foundation

/// Where the Host's screen is, seen from the Mac: the side KVM crosses at.
public typealias Side = KVMSide

public enum Computer: Hashable, Sendable {
    case mac, host

    public var other: Computer { self == .mac ? .host : .mac }
}

/// Moves the pointer over to the Host when KVM is on.
@MainActor
public protocol HostPointer {
    func crossToHost(side: Side)
}

/// One window of either computer, as the overview shows it.
public struct OverviewCard: Identifiable {
    public enum ID: Hashable, Sendable {
        case host(String)
        case mac(CGWindowID)
    }

    public enum Picture {
        case jpeg(Data)
        case image(CGImage)
    }

    public enum Icon: Equatable, Sendable {
        case png(Data)
        /// The icon of the running application.
        case application(pid_t)
        case missing
    }

    public var id: ID
    public var title: String
    public var app: String
    public var shownOn: Computer
    /// The Host's workspace, for a window that is on the Host's screen.
    public var workspace: String?
    /// It has the keyboard on the Host.
    public var isFocused: Bool
    public var picture: Picture?
    public var icon: Icon

    public var runsOn: Computer {
        switch id {
        case .mac: .mac
        case .host: .host
        }
    }

    /// Shown on the computer that does not run it.
    public var isForeign: Bool { runsOn != shownOn }

    /// What the card's button does.
    public var passTitle: String {
        switch (runsOn, shownOn) {
        case (.mac, .mac): "Show on the host"
        case (.mac, .host): "Stop showing on the host"
        case (.host, .host): "Bring to the Mac"
        case (.host, .mac): "Give back to the host"
        }
    }

    /// The name a person calls an application of the Host, from its application identifier.
    static func appName(ofClass identifier: String) -> String {
        // Omarchy's web applications are Chrome windows named `chrome-<site>__<path>-<profile>`.
        if identifier.hasPrefix("chrome-"), let end = identifier.range(of: "__") {
            return String(identifier[..<end.lowerBound].dropFirst("chrome-".count))
        }
        var name = identifier[...]
        let parts = identifier.split(separator: ".")
        if parts.count > 2, ["org", "com", "io", "net", "dev", "app"].contains(parts[0]), let last = parts.last {
            name = last
        }
        guard let first = name.first else { return "Window" }
        return first.uppercased() + name.dropFirst()
    }
}
