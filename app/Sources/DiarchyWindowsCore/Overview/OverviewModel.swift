import CoreGraphics
import DiarchyCore
import Foundation
import Observation

public enum Direction: Sendable {
    case left, right, up, down
}

/// What the overview shows and what each thing the user does in it means. It asks for lists and pictures only while the
/// panel is open, a second after the previous answer and never twice at once.
@MainActor @Observable
public final class OverviewModel {
    public nonisolated static let interval: Duration = .seconds(1)
    /// The application identifier of the Host's windows that show a Mac window: those are listed as the Mac window.
    private static let viewerClass = "diarchy-mac-window"
    private static let iconSize = 64

    public var hostSide: Side = .left
    public var kvm = false
    /// Where the two computers are drawn, in the panel's coordinates.
    public var bounds = CGRect.zero
    /// Pixels for each point on the panel's screen.
    public var scale: CGFloat = 2
    public var filter = ""
    /// Closes the panel, which then calls `close`.
    @ObservationIgnored public var onDismiss: (() -> Void)?

    @ObservationIgnored private let session: any HostSession
    @ObservationIgnored private let mac: any MacWindowSource
    @ObservationIgnored private let presenter: any HostWindowPresenter
    @ObservationIgnored private let pointer: any HostPointer
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    private var picked: OverviewCard.ID?
    /// The order in which the panel first showed the windows, so that cards do not move under the pointer.
    private var ranks: [OverviewCard.ID: Int] = [:]
    private var problems: [OverviewCard.ID: String] = [:]
    private var requests: [OverviewCard.ID: String] = [:]
    private var icons: [String: Data] = [:]
    @ObservationIgnored private var askedIcons: Set<String> = []
    /// A closed panel draws nothing: it would otherwise follow every change of a title on the Host all day.
    public private(set) var isOpen = false
    /// Counts the times the panel was opened: the answer to a jump asked in an earlier one is void.
    @ObservationIgnored private var visit = 0
    @ObservationIgnored private var loops: [Computer: Task<Void, Never>] = [:]
    @ObservationIgnored private var pauses: [Computer: Task<Void, Never>] = [:]

    public init(
        session: any HostSession, mac: any MacWindowSource, presenter: any HostWindowPresenter, pointer: any HostPointer,
        sleep: @escaping @Sendable (Duration) async throws -> Void = systemSleep
    ) {
        self.session = session
        self.mac = mac
        self.presenter = presenter
        self.pointer = pointer
        self.sleep = sleep
    }

    // MARK: Opening and closing

    public func open() {
        isOpen = true
        visit += 1
        filter = ""
        picked = nil
        problems = [:]
        askedIcons = Set(icons.keys)
        ranks = [:]
        rankNewCards()
        startLoop(.mac)
        startLoop(.host)
    }

    /// A request that is under way is left to finish.
    public func close() {
        isOpen = false
        for pause in pauses.values { pause.cancel() }
    }

    private func dismiss() {
        onDismiss?()
    }

    private func startLoop(_ computer: Computer) {
        guard loops[computer] == nil else { return }
        loops[computer] = Task {
            while isOpen {
                await refresh(computer)
                guard isOpen else { break }
                let pause = Task { [sleep] in _ = try? await sleep(Self.interval) }
                pauses[computer] = pause
                await pause.value
            }
            loops[computer] = nil
        }
    }

    private func refresh(_ computer: Computer) async {
        switch computer {
        case .mac:
            await mac.refresh(pictureWidth: pictureWidth)
        case .host:
            guard session.state == .ready else { return }
            // A failure keeps the last pictures; the next round asks again.
            try? await session.refreshPictures(of: nil, width: pictureWidth)
            for identifier in Set(session.windows.map(\.applicationClass)).subtracting(askedIcons) {
                askedIcons.insert(identifier)
                icons[identifier] = await session.icon(for: identifier, size: Self.iconSize)
            }
        }
        rankNewCards()
    }

    /// The width of the widest card in pixels, in coarse steps so that it rarely changes.
    private var pictureWidth: Int {
        let layout = layout
        let points = max(layout.mac.grid.card.width, layout.host.grid.card.width)
        return min(640, Int((points * scale / 80).rounded(.up)) * 80)
    }

    // MARK: What is shown

    public var hostState: HostSessionState { session.state }
    public var canRecordScreen: Bool { mac.canRecordScreen }
    public var canControl: Bool { mac.canControl }

    /// Why nothing can be passed now; `nil` when it can.
    public var hostProblem: String? {
        switch session.state {
        case .ready: nil
        case .connecting: "Still connecting to the host. Try again in a moment."
        case .locked: "The host is locked. Unlock it first."
        case .suspended: "Streaming is on. Switch it off to pass windows."
        case .unavailable(let reason): reason
        }
    }

    /// Sized for all windows, not only those that match the filter, so that typing does not resize the cards.
    public var layout: OverviewLayout {
        let cards = everyCard
        return OverviewLayout(
            bounds: bounds, hostSide: hostSide, hostCount: cards.count { $0.shownOn == .host },
            macCount: cards.count { $0.shownOn == .mac })
    }

    /// The cards of one computer that match the filter, in their order.
    public func cards(on computer: Computer) -> [OverviewCard] {
        let terms = filter.split(whereSeparator: \.isWhitespace)
        return ordered(computer).filter { card in
            let text = "\(card.title) \(card.app)"
            return terms.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    public var selection: OverviewCard.ID? {
        let visible = cards(on: .mac) + cards(on: .host)
        if let picked, visible.contains(where: { $0.id == picked }) { return picked }
        return visible.first?.id
    }

    /// Why this window cannot be passed now. Taking one back needs nothing from the Host.
    public func refusal(toPass card: OverviewCard) -> String? { card.isForeign ? nil : hostProblem }

    /// Why the last thing done with this window did not work.
    public func problem(with id: OverviewCard.ID) -> String? { problems[id] }

    /// What is under way for this window.
    public func progress(of id: OverviewCard.ID) -> String? { requests[id] }

    /// Every window in the order of its source: the Mac's in front first, then the Host's.
    private var everyCard: [OverviewCard] {
        let presented = Set(presenter.presented)
        let pictures = mac.pictures
        let macCards = mac.windows.map { window in
            OverviewCard(
                id: .mac(window.id), title: window.title.isEmpty ? window.app : window.title, app: window.app,
                shownOn: window.sent ? .host : .mac, workspace: nil, isFocused: false,
                picture: pictures[window.id].map(OverviewCard.Picture.image), icon: .application(window.pid))
        }
        let hostCards = session.windows.compactMap { window -> OverviewCard? in
            guard window.applicationClass != Self.viewerClass else { return nil }
            let onMac = window.taken || presented.contains(window.address)
            let app = OverviewCard.appName(ofClass: window.applicationClass)
            return OverviewCard(
                id: .host(window.address), title: window.title.isEmpty ? app : window.title, app: app,
                shownOn: onMac ? .mac : .host, workspace: onMac ? nil : window.workspace,
                isFocused: !onMac && window.focused,
                picture: session.pictures[window.address].map { .jpeg($0.jpeg) },
                icon: icons[window.applicationClass].map(OverviewCard.Icon.png) ?? .missing)
        }
        return macCards + hostCards
    }

    /// The Host's screen by workspace; otherwise, and within a workspace, in the order of first appearance.
    private func ordered(_ computer: Computer) -> [OverviewCard] {
        func place(_ offset: Int, _ card: OverviewCard) -> (Int, Int, Int) {
            let workspace = computer == .host ? card.workspace.flatMap(Int.init) ?? Int.max : 0
            return (workspace, ranks[card.id] ?? Int.max, offset)
        }
        return everyCard.enumerated()
            .filter { $0.element.shownOn == computer }
            .sorted { place($0.offset, $0.element) < place($1.offset, $1.element) }
            .map(\.element)
    }

    private func rankNewCards() {
        for card in ordered(.mac) + ordered(.host) where ranks[card.id] == nil {
            ranks[card.id] = ranks.count
        }
    }

    // MARK: Keyboard

    /// Arrow keys walk the grid of a computer and, at the edge that faces the other one, cross over to it.
    public func move(_ direction: Direction) {
        guard let current = selection else { return }
        let computer: Computer = cards(on: .mac).contains { $0.id == current } ? .mac : .host
        let other = computer.other
        let here = cards(on: computer)
        guard let index = here.firstIndex(where: { $0.id == current }) else { return }
        let layout = layout
        let columns = (computer == .mac ? layout.mac : layout.host).grid.columns
        let row = index / columns
        let column = index % columns

        let inside: Int? =
            switch direction {
            case .left: column > 0 ? index - 1 : nil
            case .right: column < columns - 1 && index + 1 < here.count ? index + 1 : nil
            case .up: row > 0 ? index - columns : nil
            case .down: row < (here.count - 1) / columns ? min(index + columns, here.count - 1) : nil
            }
        if let inside {
            picked = here[inside].id
            return
        }

        let there = cards(on: other)
        guard direction == towards(other), !there.isEmpty else { return }
        let width = (other == .mac ? layout.mac : layout.host).grid.columns
        let lastRow = (there.count - 1) / width
        let target =
            switch direction {
            case .left: min(row, lastRow) * width + width - 1
            case .right: min(row, lastRow) * width
            case .up: lastRow * width + min(column, width - 1)
            case .down: min(column, width - 1)
            }
        picked = there[min(target, there.count - 1)].id
    }

    /// The direction in which the other computer lies.
    private func towards(_ computer: Computer) -> Direction {
        let host: Direction =
            switch hostSide {
            case .left: .left
            case .right: .right
            case .top: .up
            case .bottom: .down
            }
        guard computer == .mac else { return host }
        return switch host {
        case .left: .right
        case .right: .left
        case .up: .down
        case .down: .up
        }
    }

    public func activateSelection() {
        if let selection { activate(selection) }
    }

    // MARK: Actions

    /// A click or Return: go to the window.
    public func activate(_ id: OverviewCard.ID) {
        guard requests[id] == nil, let card = everyCard.first(where: { $0.id == id }) else { return }
        problems[id] = nil
        switch id {
        case .mac(let window):
            mac.activate(window)
            dismiss()
        case .host(let address):
            if presenter.presented.contains(address) {
                presenter.focus(address)
                dismiss()
            } else if card.shownOn == .host, kvm {
                jump(to: address)
            } else if bringToMac(address) {
                dismiss()
            }
        }
    }

    /// The card's button: show the window on the other computer, or take it back.
    public func pass(_ id: OverviewCard.ID) {
        guard requests[id] == nil, let card = everyCard.first(where: { $0.id == id }) else { return }
        problems[id] = refusal(toPass: card)
        guard problems[id] == nil else { return }
        switch id {
        case .host(let address):
            if card.shownOn == .host {
                _ = bringToMac(address)
            } else if presenter.presented.contains(address) {
                presenter.giveBack(address)
            } else {
                request(id, "Giving back…") { [session] () async throws(HostRequestError) in try await session.give(address) }
            }
        case .mac(let window):
            if card.shownOn == .host {
                mac.stopSending(window)
            } else {
                request(id, "Sending…") { [mac] () async throws(HostRequestError) in try await mac.send(window) }
            }
        }
    }

    /// A card let go over a computer; over its own, or over neither, nothing happens.
    public func drop(_ id: OverviewCard.ID, on computer: Computer?) {
        guard let computer, everyCard.contains(where: { $0.id == id && $0.shownOn != computer }) else { return }
        pass(id)
    }

    public func computer(at point: CGPoint) -> Computer? {
        let layout = layout
        if layout.mac.frame.contains(point) { return .mac }
        return layout.host.frame.contains(point) ? .host : nil
    }

    private func bringToMac(_ address: String) -> Bool {
        if let hostProblem {
            problems[.host(address)] = hostProblem
            return false
        }
        guard let window = session.windows.first(where: { $0.address == address }) else { return false }
        presenter.bringToMac(window)
        return true
    }

    private func jump(to address: String) {
        if let hostProblem {
            problems[.host(address)] = hostProblem
            return
        }
        let asked = visit
        request(.host(address), "Going there…") { [weak self, session] () async throws(HostRequestError) in
            try await session.jump(to: address)
            // Escape while the Host was answering means that the user stays here.
            guard let self, isOpen, asked == visit else { return }
            // macOS lets only a trusted process move the pointer.
            guard mac.canControl else {
                problems[.host(address)] = 
                    "Focused on the host. Allow Diarchy under \(ControlPermission.current.page) to move the pointer there."
                return
            }
            dismiss()
            pointer.crossToHost(side: hostSide)
        }
    }

    private func request(
        _ id: OverviewCard.ID, _ progress: String, _ work: @escaping @MainActor () async throws(HostRequestError) -> Void
    ) {
        requests[id] = progress
        Task {
            do throws(HostRequestError) {
                try await work()
            } catch {
                problems[id] = error.message
            }
            requests[id] = nil
        }
    }
}
