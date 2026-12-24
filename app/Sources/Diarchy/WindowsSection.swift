import AppKit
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
                PermissionWarning(
                    text: "Screen Recording is off, so the host cannot show windows of this Mac. Allow Diarchy, then "
                        + "quit and open it again.",
                    button: "Allow Screen Recording…"
                ) {
                    CGRequestScreenCaptureAccess()
                    PermissionWarning.openPrivacySettings("Privacy_ScreenCapture")
                }
            }
            if !status.canControl { ControlWarning(windows: true, files: model.linkEnabled) }
            if !status.shortcutProblem.isEmpty { InlineMessage(.warning, status.shortcutProblem) }
            if status.state == .unavailable { HostUnavailable(message: status.message) }
        }
        ForEach(model.windowsHostActions, id: \.id) { RequiredActionRow(action: $0) }
    }
}
