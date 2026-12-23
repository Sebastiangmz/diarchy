import AppKit
import DiarchyCore
import DiarchyWindowsCore
import SwiftUI

/// The two computers, placed as their screens are, with the edge between them that the pointer crosses.
struct OverviewView: View {
    private static let space = "overview"

    let model: OverviewModel
    let images: OverviewImages
    /// Runs something that may make another window take the keyboard without closing the panel.
    let keepingPanel: (() -> Void) -> Void
    let dismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    /// Gesture state, so that a drag whose card disappears under the pointer is over too.
    @GestureState private var drag: Drag?

    /// A card on its way, under the pointer.
    private struct Drag {
        var card: OverviewCard.ID
        var location: CGPoint
    }

    var body: some View {
        if model.isOpen { overview }
    }

    @ViewBuilder private var overview: some View {
        let layout = model.layout
        // Read once: asking for it walks every window, which each card would otherwise repeat.
        let selection = model.selection
        let dragged = drag.flatMap { drag in
            (model.cards(on: .mac) + model.cards(on: .host)).first { $0.id == drag.card }
        }
        ZStack(alignment: .topLeading) {
            // Darker than the material alone, so that a bright desktop behind does not compete with the pictures.
            Color.black.opacity(reduceTransparency ? 1 : contrast == .increased ? 0.8 : 0.55)
                .onTapGesture(perform: dismiss)
            if model.bounds.width > 0 {
                FilterField(model: model, dismiss: dismiss)
                    .frame(width: 340)
                    .position(x: model.bounds.midX, y: model.bounds.minY - 30)
                area(.mac, layout.mac, selection: selection, dragged: dragged)
                area(.host, layout.host, selection: selection, dragged: dragged)
                seam(layout, towards: dragged?.shownOn.other)
                footer
                    .frame(width: model.bounds.width, height: 32)
                    .position(x: model.bounds.midX, y: model.bounds.maxY + 20)
            }
            if let drag, let dragged { ghost(dragged, at: drag.location, size: layout) }
        }
        .coordinateSpace(name: Self.space)
        .ignoresSafeArea()
        .onChange(of: selection) { _, selection in
            // The keyboard stays in the filter, so VoiceOver is told what the arrows select.
            guard NSWorkspace.shared.isVoiceOverEnabled,
                let card = (model.cards(on: .mac) + model.cards(on: .host)).first(where: { $0.id == selection })
            else { return }
            AccessibilityNotification.Announcement(card.spokenName).post()
        }
    }

    // MARK: A computer

    private func area(
        _ computer: Computer, _ area: OverviewLayout.Area, selection: OverviewCard.ID?, dragged: OverviewCard?
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: computer == .mac ? 18 : 0)
        let isTarget = dragged.map { $0.shownOn != computer } ?? false
        let isOver = isTarget && drag.map { area.frame.contains($0.location) } == true
        let cards = model.cards(on: computer)

        return ZStack(alignment: .topLeading) {
            shape
                .fill(computer.tint.opacity(isOver ? 0.24 : isTarget ? 0.12 : 0.05))
                .strokeBorder(
                    computer.tint.opacity(isTarget || contrast == .increased ? 1 : 0.3),
                    style: StrokeStyle(lineWidth: isTarget ? 2.5 : 1, dash: isTarget && !isOver ? [10, 7] : []))
                .onTapGesture(perform: dismiss)
            heading(computer, count: cards.count)
                .padding(.horizontal, 14)
                .frame(width: area.frame.width, height: OverviewLayout.headingHeight)
                .allowsHitTesting(false)
            Group {
                if cards.isEmpty {
                    empty(computer)
                        .frame(width: area.content.width, height: area.content.height)
                        .allowsHitTesting(false)
                } else {
                    grid(cards, area, selection: selection)
                }
            }
            // Faded while the Host cannot take or give focus to its windows.
            .opacity(computer == .host && model.hostProblem != nil && !cards.isEmpty ? 0.5 : 1)
            .offset(x: area.content.minX - area.frame.minX, y: OverviewLayout.headingHeight)
            if isTarget, let dragged {
                dropLabel(dragged)
                    .frame(width: area.frame.width, height: area.frame.height)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: area.frame.width, height: area.frame.height)
        .position(x: area.frame.midX, y: area.frame.midY)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Windows on the \(computer == .mac ? "Mac" : "host")")
    }

    private func heading(_ computer: Computer, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: computer.symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(computer.tint)
            Text(computer.name).font(.system(size: 24, weight: .bold))
            Text("\(count)").font(.system(size: 15).monospacedDigit()).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            if computer == .host { hostNote }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// What a click does there, or why the Host cannot take windows.
    @ViewBuilder private var hostNote: some View {
        switch model.hostState {
        case .ready:
            Text(model.kvm ? "Click to go there" : "Click to bring to the Mac")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        case .connecting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Connecting…").font(.system(size: 12))
            }
        case .locked, .suspended, .unavailable:
            if let problem = model.hostProblem, !model.cards(on: .host).isEmpty {
                Label(problem, systemImage: "lock.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Computer.host.tint)
                    .help(problem)
            }
        }
    }

    private func grid(_ cards: [OverviewCard], _ area: OverviewLayout.Area, selection: OverviewCard.ID?) -> some View {
        let grid = area.grid
        let columns = Array(
            repeating: GridItem(.fixed(grid.card.width), spacing: OverviewLayout.spacing), count: grid.columns)
        let cells = LazyVGrid(columns: columns, spacing: OverviewLayout.spacing) {
            ForEach(cards) { card in
                cell(card, size: grid.card, selected: selection == card.id)
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: cards.map(\.id))

        return Group {
            if grid.scrolls {
                // Wider by the selection's ring, which the scroll view would cut.
                ScrollViewReader { scroll in
                    ScrollView {
                        cells
                            .frame(maxWidth: .infinity)
                            .background(Color.clear.contentShape(Rectangle()).onTapGesture(perform: dismiss))
                    }
                    // Room for the selection's ring, also for the card that the arrows scroll to.
                    .contentMargins([.horizontal, .vertical], 5, for: .scrollContent)
                    .onChange(of: selection) { _, selection in
                        if let selection { scroll.scrollTo(selection) }
                    }
                }
                .frame(width: area.content.width + 10, height: area.content.height + 5)
                .offset(x: -5, y: -5)
            } else {
                cells.frame(width: area.content.width, height: area.content.height, alignment: .top)
            }
        }
    }

    private func cell(_ card: OverviewCard, size: CGSize, selected: Bool) -> some View {
        OverviewCardView(
            card: card, size: size, picture: images.picture(of: card), icon: images.icon(of: card),
            selected: selected, progress: model.progress(of: card.id), problem: model.problem(with: card.id),
            passSymbol: symbol(towards: card.shownOn.other),
            activate: { model.activate(card.id) },
            pass: { keepingPanel { model.pass(card.id) } }
        )
        .opacity(drag?.card == card.id ? 0.3 : 1)
        .gesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.space))
                .updating($drag) { value, drag, _ in drag = Drag(card: card.id, location: value.location) }
                .onEnded { value in
                    keepingPanel { model.drop(card.id, on: model.computer(at: value.location)) }
                })
    }

    private func empty(_ computer: Computer) -> some View {
        let symbol: String
        let text: String
        if !model.filter.isEmpty {
            symbol = "magnifyingglass"
            text = "No window matches “\(model.filter)”."
        } else if computer == .mac {
            symbol = "macwindow"
            text = "No windows on this Mac.\nDrag one over from the host."
        } else {
            switch model.hostState {
            case .ready:
                symbol = "macwindow"
                text = "No windows on the host's screen.\nDrag a Mac window here to show it there."
            case .connecting:
                symbol = "network"
                text = "Connecting to the host…"
            case .locked:
                symbol = "lock.fill"
                text = model.hostProblem ?? ""
            case .suspended:
                symbol = "pause.circle"
                text = model.hostProblem ?? ""
            case .unavailable:
                symbol = "exclamationmark.triangle"
                text = model.hostProblem ?? ""
            }
        }
        return VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 28)).foregroundStyle(computer.tint)
            Text(text)
                .font(.system(size: 13))
                .multilineTextAlignment(.center)
                .foregroundStyle(.primary.opacity(0.85))
                .frame(maxWidth: 320)
        }
    }

    // MARK: Passing

    private func symbol(towards computer: Computer) -> String {
        let toHost =
            switch model.hostSide {
            case .left: "arrow.left"
            case .right: "arrow.right"
            case .top: "arrow.up"
            case .bottom: "arrow.down"
            }
        guard computer == .mac else { return toHost }
        return switch model.hostSide {
        case .left: "arrow.right"
        case .right: "arrow.left"
        case .top: "arrow.down"
        case .bottom: "arrow.up"
        }
    }

    private func dropLabel(_ card: OverviewCard) -> some View {
        let refusal = model.refusal(toPass: card)
        return Label(refusal ?? "Drop to \(card.passTitle.prefix(1).lowercased() + card.passTitle.dropFirst())",
            systemImage: refusal == nil ? symbol(towards: card.shownOn.other) : "nosign")
            .font(.system(size: 17, weight: .bold))
            .multilineTextAlignment(.center)
            .foregroundStyle(.black)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(card.shownOn.other.tint, in: RoundedRectangle(cornerRadius: card.shownOn.other.corner))
            .padding(20)
    }

    private func ghost(_ card: OverviewCard, at point: CGPoint, size layout: OverviewLayout) -> some View {
        let grid = (card.shownOn == .mac ? layout.mac : layout.host).grid
        let width = min(grid.card.width, 220)
        return OverviewCardView(
            card: card, size: OverviewLayout.cardSize(width: width), picture: images.picture(of: card),
            icon: images.icon(of: card), selected: false, progress: nil, problem: nil,
            passSymbol: symbol(towards: card.shownOn.other), activate: {}, pass: {}
        )
        .padding(8)
        // Its caption must stay readable over the cards it passes.
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: card.runsOn.corner))
        .opacity(0.94)
        .position(point)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The edge between the screens; it lights up in the colour of where the dragged window goes.
    private func seam(_ layout: OverviewLayout, towards target: Computer?) -> some View {
        let stacked = model.hostSide == .top || model.hostSide == .bottom
        let first = layout.host.frame.origin.x + layout.host.frame.origin.y
            < layout.mac.frame.origin.x + layout.mac.frame.origin.y ? layout.host.frame : layout.mac.frame
        let length = (stacked ? model.bounds.width : model.bounds.height) - 48
        let thickness: CGFloat = target == nil ? 2 : 4
        return Capsule()
            .fill(target?.tint ?? .white.opacity(0.25))
            .shadow(color: target?.tint ?? .clear, radius: 8)
            .frame(width: stacked ? length : thickness, height: stacked ? thickness : length)
            .position(
                x: stacked ? model.bounds.midX : first.maxX + OverviewLayout.seam / 2,
                y: stacked ? first.maxY + OverviewLayout.seam / 2 : model.bounds.midY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    // MARK: Permissions

    @ViewBuilder private var footer: some View {
        if model.canRecordScreen && model.canControl {
            Text("Arrows select · Return goes to the window · Drag a window across to pass it · Esc closes")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
        } else {
            HStack(spacing: 28) {
                if !model.canRecordScreen {
                    missing("Screen Recording is off: Mac windows show no picture.", ask: Permissions.askToRecordScreen)
                }
                if !model.canControl {
                    missing(
                        "\(ControlPermission.current.page) is off: a click only brings the app forward.",
                        ask: Permissions.askToControl)
                }
            }
        }
    }

    private func missing(_ text: String, ask: @escaping @MainActor () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).font(.system(size: 12)).lineLimit(1)
            Button("Allow…") {
                // The panel is above everything, macOS's question and System Settings included.
                dismiss()
                ask()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}
