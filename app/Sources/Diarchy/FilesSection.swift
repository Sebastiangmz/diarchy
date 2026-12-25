import DiarchyCore
import SwiftUI

/// Settings › Screens: the clipboard and files link, and what dragging files over the edge needs.
struct FilesSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            Toggle("Share the Clipboard and Files With the Host", isOn: enabled)
                .disabled(!model.hasConfig)
            if let error = model.link?.error { InlineMessage(.error, error) }
            if model.linkEnabled { missing }
            ForEach(model.filesHostActions, id: \.id) { RequiredActionRow(action: $0) }
        } header: {
            Text("Clipboard & Files")
        } footer: {
            Text(
                "Drag a file over the edge of the screen and drop it anywhere on the other computer. Carrying it over "
                    + "needs KVM, and Diarchy allowed under \(ControlPermission.current.page). Without them, let go at "
                    + "the edge and it goes to the Drop folder.")
        }
    }

    private var enabled: Binding<Bool> {
        Binding(get: { model.linkEnabled }, set: { value in Task { await model.setLinkEnabled(value) } })
    }

    @ViewBuilder
    private var missing: some View {
        if let status = model.windows?.status {
            // The Windows section says it for both while window passing is on.
            if !status.canControl, !model.windowsEnabled { ControlWarning(windows: false, files: true) }
            if status.files.state == .unavailable { HostUnavailable(message: status.files.message) }
        }
    }
}
