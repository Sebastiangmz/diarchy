import AppKit
import ApplicationServices
import DiarchyCore
import SwiftUI

/// Settings › Screens: the switch for passing windows and, only when something is missing, what to do about it.
struct WindowsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            Toggle("Pass Windows Between the Mac and the Host", isOn: enabled)
                .disabled(!model.hasConfig)
            if model.windowsEnabled { missing }
        } header: {
            Text("Windows")
        } footer: {
            Text("Press ⌃⌘O to see the windows of both computers. Drag one to the other side to pass it.")
        }
    }

    private var enabled: Binding<Bool> {
        Binding(get: { model.windowsEnabled }, set: { value in Task { await model.setWindowsEnabled(value) } })
    }

    @ViewBuilder
    private var missing: some View {
        if let status = model.windows?.status {
            if !status.canRecordScreen {
                permission(
                    "Screen Recording is off, so the host cannot show windows of this Mac. Allow Diarchy, then quit "
                        + "and open it again.",
                    button: "Allow Screen Recording…"
                ) {
                    CGRequestScreenCaptureAccess()
                    Self.openPrivacySettings("Privacy_ScreenCapture")
                }
            }
            if !status.canControl {
                let control = ControlPermission.current
                permission(
                    "\(control.page) is off, so the host cannot click or type in windows of this Mac. \(control.steps)",
                    button: "Open \(control.page)…"
                ) {
                    // The value of `kAXTrustedCheckOptionPrompt`, which Swift 6 does not let us read.
                    AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                    Self.openPrivacySettings("Privacy_Accessibility")
                }
            }
            if !status.shortcutProblem.isEmpty { InlineMessage(.warning, status.shortcutProblem) }
            if status.state == .unavailable { unavailable(status.message) }
        }
        ForEach(model.windowsHostActions, id: \.id) { RequiredActionRow(action: $0) }
    }

    private func permission(_ text: String, button: String, allow: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            InlineMessage(.warning, text)
            Button(button, action: allow)
                .secondaryActionStyle()
        }
    }

    private func unavailable(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            InlineMessage(.warning, message)
            // What the helper says of a host whose Diarchy is older than the app.
            if message.hasPrefix("Update Diarchy on the host") {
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

    private static func openPrivacySettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }
}
