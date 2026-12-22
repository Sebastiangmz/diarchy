import AppKit
import DiarchyCore
import SwiftUI

extension HostPanelModel {
    /// One per process, so a popover that SwiftUI rebuilds cannot start a second poll.
    static let live = HostPanelModel(fetch: {
        try await HostAgentClient(runner: ProcessCommandRunner(), paths: .live()).metrics()
    })
}

/// The host in the menu bar: one line per fact, then `Open terminal`.
struct HostPanelView: View {
    /// The height of a hybrid laptop's lines, held by every state so the popover does not jump.
    private static let minContentHeight: CGFloat = 184

    @Environment(AppModel.self) private var model
    @State private var terminalError: String?
    private let panel = HostPanelModel.live

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            heading
            content
                .frame(maxWidth: .infinity, minHeight: Self.minContentHeight, alignment: .top)
            MenuRow("Open terminal", symbol: "terminal", action: openTerminal)
            if let terminalError { InlineMessage(.error, terminalError) }
        }
        .onChange(of: model.isMenuPresented, initial: true) { _, presented in
            if presented { terminalError = nil }
            panel.setVisible(presented)
        }
        // The view also goes away when the configuration does, with the menu still open.
        .onDisappear { panel.setVisible(false) }
    }

    private var heading: some View {
        let reason: String? = if case .stale(_, _, let reason) = panel.state { reason } else { nil }
        return HStack(spacing: 4) {
            Text("Omarchy host")
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if reason != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("No new data")
            }
            if let note = panel.state.note {
                Text(note)
                    .monospacedDigit()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .help(reason ?? "")
        .accessibilityElement(children: .combine)
        .accessibilityHint(reason ?? "")
    }

    @ViewBuilder
    private var content: some View {
        switch panel.state {
        case .loading:
            lines(HostMetrics().rows)
                .accessibilityHidden(true)
        case .data(let metrics):
            lines(metrics.rows)
        case .stale(let metrics, _, _):
            lines(metrics.rows)
                .opacity(0.6)
        case .offline(let reason):
            VStack(spacing: 6) {
                Image(systemName: "wifi.slash")
                    .font(.title2)
                    .accessibilityHidden(true)
                Text("Host not available")
                    .font(.callout.weight(.semibold))
                Text(reason)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(minHeight: Self.minContentHeight)
        }
    }

    private func lines(_ rows: [HostPanelRow]) -> some View {
        VStack(spacing: 6) {
            ForEach(rows) { HostPanelLine(row: $0) }
        }
    }

    private func openTerminal() {
        Task {
            terminalError = await TerminalLauncher(
                paths: .live(), runner: ProcessCommandRunner(),
                ghostty: NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.mitchellh.ghostty")
            ).open()
        }
    }
}

private struct HostPanelLine: View {
    let row: HostPanelRow

    var body: some View {
        let attention = row.needsAttention
        VStack(spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: row.symbol)
                    .frame(width: 18)
                    .foregroundStyle(attention ? Color.orange : Color.secondary)
                Text(row.title)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Spacer(minLength: 0)
                Text(row.value)
                    .monospacedDigit()
                    .foregroundStyle(attention ? Color.orange : Color.primary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let fraction = row.fraction {
                Capsule()
                    .fill(.quaternary)
                    .overlay(alignment: .leading) {
                        GeometryReader { track in
                            Capsule()
                                .fill(attention ? Color.orange : Color.secondary)
                                .frame(width: track.size.width * fraction)
                        }
                    }
                    .frame(height: 3)
                    .padding(.leading, 26)
            }
        }
        .font(.callout)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.spoken)
    }
}
