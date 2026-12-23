import AppKit
import DiarchyWindowsCore
import SwiftUI

/// A window: its picture in the shape of the computer that runs it, then application icon and title.
struct OverviewCardView: View {
    let card: OverviewCard
    let size: CGSize
    let picture: CGImage?
    let icon: NSImage?
    let selected: Bool
    let progress: String?
    let problem: String?
    /// Points towards the other computer.
    let passSymbol: String
    let activate: () -> Void
    let pass: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 0) {
            preview
                .frame(width: size.width, height: size.height - OverviewLayout.captionHeight)
            caption
                .frame(width: size.width, height: OverviewLayout.captionHeight)
        }
        .background {
            if selected || hovering {
                RoundedRectangle(cornerRadius: card.runsOn.corner)
                    .fill(.white.opacity(selected ? 0.16 : 0.07))
                    .stroke(.white, lineWidth: selected ? 2.5 : 0)
                    .padding(-4)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: activate)
        .help(card.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(card.spokenName)
        .accessibilityValue(progress ?? problem ?? "")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, activate)
        .accessibilityAction(named: card.passTitle, pass)
    }

    /// The window's own outline, as large as the card allows.
    private var windowSize: CGSize {
        let room = CGSize(width: size.width, height: size.height - OverviewLayout.captionHeight)
        guard let picture, picture.width > 0, picture.height > 0 else { return room }
        let ratio = min(room.width / CGFloat(picture.width), room.height / CGFloat(picture.height))
        return CGSize(width: CGFloat(picture.width) * ratio, height: CGFloat(picture.height) * ratio)
    }

    private var preview: some View {
        let shape = RoundedRectangle(cornerRadius: card.runsOn.corner)
        return ZStack {
            if let picture {
                Image(decorative: picture, scale: 1).resizable().interpolation(.high)
            } else {
                Color.white.opacity(0.08)
                if let icon {
                    Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit).frame(width: 48, height: 48)
                } else {
                    Image(systemName: "macwindow").font(.system(size: 34)).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: windowSize.width, height: windowSize.height)
        .clipShape(shape)
        .overlay(shape.strokeBorder(border, lineWidth: borderWidth))
        .shadow(color: .black.opacity(card.runsOn == .mac ? 0.5 : 0), radius: 7, y: 3)
        .overlay(alignment: .bottomLeading) { if card.isForeign { badge.padding(5) } }
        .overlay(alignment: .topTrailing) { if (hovering || selected) && progress == nil { passButton.padding(5) } }
        .overlay { if let progress { underWay(progress) } }
        .overlay(alignment: .bottom) { if let problem { failure(problem) } }
    }

    private var border: Color {
        let strong = contrast == .increased
        switch card.runsOn {
        case .mac: return .white.opacity(strong ? 0.8 : 0.22)
        // Hyprland draws the focused window's border bright, the others quiet.
        case .host: return Computer.host.tint.opacity(card.isFocused || strong ? 1 : 0.5)
        }
    }

    private var borderWidth: CGFloat {
        let width: CGFloat = card.runsOn == .mac ? 1 : (card.isFocused ? 2.5 : 1.5)
        return contrast == .increased ? width + 1 : width
    }

    private var badge: some View {
        Label("Runs on \(card.runsOn.name)", systemImage: card.runsOn.symbol)
            .font(.system(size: 10, weight: .bold))
            .lineLimit(1)
            .foregroundStyle(.black)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(card.runsOn.tint, in: RoundedRectangle(cornerRadius: card.runsOn.corner))
    }

    private var passButton: some View {
        let shape = RoundedRectangle(cornerRadius: card.runsOn.corner * 0.8)
        return Button(action: pass) {
            Image(systemName: passSymbol)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.black)
                .frame(width: 28, height: 28)
                .background(card.shownOn.other.tint, in: shape)
                .overlay(shape.strokeBorder(.black.opacity(0.5)))
        }
        .buttonStyle(.plain)
        .help(card.passTitle)
    }

    private func underWay(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text).font(.system(size: 12, weight: .semibold))
        }
        .padding(8)
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
    }

    private func failure(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).lineLimit(3)
        }
        .font(.system(size: 11))
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.black.opacity(0.9))
    }

    private var caption: some View {
        HStack(spacing: 6) {
            if let icon {
                Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit).frame(width: 18, height: 18)
            } else {
                Image(systemName: "macwindow").foregroundStyle(.secondary).frame(width: 18)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(card.title).font(.system(size: 12, weight: .semibold)).truncationMode(.middle)
                Text(card.detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 2)
    }
}

extension OverviewCard {
    /// The second line: what the title does not already say.
    var detail: String {
        var parts = title == app ? [] : [app]
        if let workspace { parts.append(Int(workspace) == nil ? workspace : "workspace \(workspace)") }
        return parts.joined(separator: " · ")
    }

    var spokenName: String {
        var parts = [title, detail, "runs on the \(runsOn == .mac ? "Mac" : "host")"]
        if isForeign { parts.append("shown on the \(shownOn == .mac ? "Mac" : "host")") }
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
