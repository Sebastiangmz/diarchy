import DiarchyCore
import SwiftUI

/// The menu's windows of both computers: what is away, the overview, and the way to bring everything back.
struct WindowsRow: View {
    @Environment(AppModel.self) private var model
    let snapshot: WindowsHelperSnapshot

    private var shortcut: String? { snapshot.status?.shortcutProblem.isEmpty == false ? nil : "⌃⌘O" }

    var body: some View {
        let windows = WindowsPresentation(snapshot)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "macwindow.on.rectangle")
                    .foregroundStyle(windows.tone.color)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Windows")
                    Text(windows.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            VStack(spacing: 2) {
                MenuRow("Show All Windows", symbol: "rectangle.grid.2x2", shortcut: shortcut) {
                    model.showAllWindows()
                }
                .disabled(snapshot.status == nil)
                if windows.windowsAway {
                    MenuRow("Give All Windows Back", symbol: "arrow.uturn.backward") { model.giveBackAllWindows() }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}
