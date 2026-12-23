import DiarchyCore
import SwiftUI

/// A privileged step on the host: why it is wanted and the command to copy. The app never runs it.
struct RequiredActionRow: View {
    let action: RequiredAction

    var body: some View {
        let isRequired = action.severity == .required
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: isRequired ? "exclamationmark.triangle.fill" : "info.circle")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isRequired ? Color.orange : Color.secondary)
                    .accessibilityHidden(true)
                Text(action.title)
                    .font(.body.weight(isRequired ? .semibold : .regular))
                Spacer()
                Text(isRequired ? "Required" : "Recommended")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(action.reason)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !action.command.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    CodeBlock(text: action.command)
                    CopyButton(text: action.command)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }
}
