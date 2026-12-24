import DiarchyCore
import SwiftUI

/// The menu's drags on their way, under the link they belong to.
struct TransferRows: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ForEach(model.transfers) { transfer in
            HStack(spacing: 10) {
                Image(systemName: transfer.toHost ? "arrow.up.doc" : "arrow.down.doc")
                    .foregroundStyle(.secondary)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(transfer.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(transfer.detail)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Stop") { model.stopTransfer(transfer.id) }
                    .secondaryActionStyle()
                    .controlSize(.small)
                    .accessibilityLabel(transfer.stopLabel)
            }
        }
    }
}
