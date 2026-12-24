import AppKit
import ApplicationServices
import DiarchyCore
import SwiftUI

/// What keeps the helper from a part of its work, as the Settings sections of windows and files show it.
struct PermissionWarning: View {
    let text: String
    let button: String
    let allow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            InlineMessage(.warning, text)
            Button(button, action: allow)
                .secondaryActionStyle()
        }
    }

    static func openPrivacySettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Accessibility is missing: what that stops of the jobs that are on, and the way to allow it.
struct ControlWarning: View {
    let windows: Bool
    let files: Bool

    var body: some View {
        let control = ControlPermission.current
        let stopped =
            switch (windows, files) {
            case (true, true):
                "the host cannot click or type in windows of this Mac, and files cannot be carried over the edge"
            case (true, false): "the host cannot click or type in windows of this Mac"
            default: "files cannot be carried over the edge"
            }
        PermissionWarning(
            text: "\(control.page) is off, so \(stopped). \(control.steps)", button: "Open \(control.page)…"
        ) {
            // The value of `kAXTrustedCheckOptionPrompt`, which Swift 6 does not let us read.
            AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            PermissionWarning.openPrivacySettings("Privacy_Accessibility")
        }
    }
}

/// Why the helper cannot work with the host, with the install button when that is the cure.
struct HostUnavailable: View {
    @Environment(AppModel.self) private var model
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            InlineMessage(.warning, message)
            // What the helper says of a host whose Diarchy is older than the app, or misses a service.
            if message.hasPrefix("Update Diarchy on the host") || message.hasSuffix("Install on the host again.") {
                HStack(spacing: 8) {
                    Button("Install on Host") { Task { await model.installHost(streaming: false) } }
                        .secondaryActionStyle()
                        .disabled(model.isBusy || model.installBlockedReason != nil)
                        .help(model.installBlockedReason ?? "")
                    if model.installRunning { ProgressView().controlSize(.small) }
                }
            }
        }
    }
}
