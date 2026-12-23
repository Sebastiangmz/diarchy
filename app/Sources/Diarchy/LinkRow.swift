import DiarchyCore
import SwiftUI

/// The menu's clipboard and files link: what it is doing and the switch that keeps it on or off.
struct LinkRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let link = model.linkPresentation
        HStack(spacing: 10) {
            Image(systemName: "doc.on.clipboard")
                .foregroundStyle(link.tone.color)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Clipboard & Files")
                Text(link.text)
                    .font(.caption)
                    .foregroundStyle(link.tone == .error ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Toggle("Clipboard and Files", isOn: enabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!model.hasConfig)
        }
        .accessibilityElement(children: .contain)
        // A link that waits for the host changes by itself: look again while the menu is open and it still waits.
        .task(id: model.isMenuPresented && model.linkIsWaiting) {
            while model.isMenuPresented && model.linkIsWaiting {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await model.refreshLink()
            }
        }
    }

    private var enabled: Binding<Bool> {
        Binding(get: { model.linkEnabled }, set: { value in Task { await model.setLinkEnabled(value) } })
    }
}
