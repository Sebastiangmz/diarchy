import AppKit
import ApplicationServices
import DiarchyWindowsCore
import SwiftUI

/// How the two computers are told apart. A window keeps the shape of the computer that *runs* it wherever it is shown:
/// round corners and a soft shadow for the Mac, the square corners and coloured border of Hyprland for the Host.
extension Computer {
    var name: String { self == .mac ? "Mac" : "Host" }
    var symbol: String { self == .mac ? "laptopcomputer" : "pc" }

    var tint: Color {
        switch self {
        case .mac: Color(red: 0.66, green: 0.78, blue: 0.96)
        case .host: Color(red: 0.91, green: 0.70, blue: 0.40)
        }
    }

    var corner: CGFloat { self == .mac ? 10 : 0 }
}

/// The permissions of the Mac windows. Asking adds Diarchy to the list in System Settings.
@MainActor
enum Permissions {
    static func askToRecordScreen() {
        CGRequestScreenCaptureAccess()
        open("Privacy_ScreenCapture")
    }

    static func askToControl() {
        // The value of `kAXTrustedCheckOptionPrompt`, a global variable that Swift 6 does not let us read.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        open("Privacy_Accessibility")
    }

    /// macOS shows its own question only the first time, or never, so the page is opened as well.
    private static func open(_ page: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(page)") else { return }
        NSWorkspace.shared.open(url)
    }
}
