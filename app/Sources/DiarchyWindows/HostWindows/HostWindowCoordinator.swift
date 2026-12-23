import AppKit
import DiarchyWindowsCore
import Observation

/// The Host windows that are on the Mac.
@MainActor @Observable
final class HostWindowCoordinator: HostWindowPresenter {
    private(set) var presented: [String] = []
    /// Called after each change of `presented`: the helper becomes a regular application or goes back.
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private let session: any HostSession
    @ObservationIgnored private var open: [HostWindowController] = []
    /// Closed on the Mac, with an answer of the Host still to come.
    @ObservationIgnored private var closing: [HostWindowController] = []
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var menu: HostMenu?

    init(session: any HostSession) {
        self.session = session
        let events = session.events()
        Task { [weak self] in
            for await event in events { self?.handle(event) }
        }
        menu = HostMenu { [weak self] in
            Task { await self?.giveBackAll() }
        }
        // AppKit does not hand the release of a key to the window while Command is down.
        NSEvent.addLocalMonitorForEvents(matching: .keyUp) { event in
            guard event.modifierFlags.contains(.command), let view = event.window?.firstResponder as? HostVideoView else {
                return event
            }
            view.keyUp(with: event)
            return nil
        }
        // Tiling window managers focus a window with a click of their own, at no place at all. One that falls between a
        // press and its release makes AppKit forget the view, and the button would stay down on the Host.
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { event in
            guard let view = event.window?.firstResponder as? HostVideoView, view.hasLeftButtonDown,
                event.locationInWindow.x.isFinite
            else { return event }
            if event.type == .leftMouseUp { view.mouseUp(with: event) } else { view.mouseDragged(with: event) }
            return nil
        }
    }

    func bringToMac(_ window: HostWindow) {
        if controller(window.address) != nil { return focus(window.address) }
        let controller = make(window, size: NSSize(width: window.width, height: window.height), opened: nil)
        place(controller.window, over: nil)
        controller.sizeChanged()
        // Without a connection there is nothing to ask yet; it is taken when the connection is up.
        switch session.state {
        case .connecting, .unavailable: controller.checkConnection()
        case .ready, .locked, .suspended: break
        }
        show(controller)
    }

    func giveBack(_ address: String) {
        controller(address)?.apply(.closedByUser)
    }

    /// Also for the end of the helper: it returns after 3 s at the latest.
    func giveBackAll() async {
        // The Host can hold windows that have none here: a `give` that was lost, or a `take` that was answered too late.
        let handled = Set((open + closing).map(\.address))
        let left = session.windows.filter { $0.taken && !handled.contains($0.address) }
        for controller in open { controller.apply(.closedByUser) }
        let waited = closing
        let given = left.map { window in Task { [session] in try? await session.give(window.address) } }
        await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Void, Never>? = continuation
            let finish = {
                waiting?.resume()
                waiting = nil
            }
            Task {
                for controller in waited { await controller.idle() }
                for give in given { _ = await give.value }
                finish()
            }
            Task {
                try? await Task.sleep(for: .seconds(3))
                finish()
            }
        }
    }

    func focus(_ address: String) {
        guard let controller = controller(address) else { return }
        if controller.window.isMiniaturized { controller.window.deminiaturize(nil) }
        show(controller)
    }

    private func controller(_ address: String) -> HostWindowController? { open.first { $0.address == address } }

    private func handle(_ event: HostWindowEvent) {
        switch event {
        case .opened(let window, let placement, let parent):
            guard controller(window.address) == nil else { return }
            let parent = parent.flatMap(controller)?.window
            let controller = make(window, size: NSSize(width: placement.width, height: placement.height), opened: placement)
            place(controller.window, over: parent)
            controller.sizeChanged()
            if let parent, !parent.isKeyWindow {
                // A dialog of a window in the background must not take the keyboard from what the user does.
                controller.window.order(.above, relativeTo: parent.windowNumber)
            } else {
                show(controller)
            }
        case .gone(let address, _): controller(address)?.apply(.gone)
        case .sendRequested(let address):
            if controller(address) != nil {
                focus(address)
            } else if let window = session.windows.first(where: { $0.address == address }) {
                bringToMac(window)
            }
        }
    }

    private func make(_ window: HostWindow, size: NSSize, opened: Placement?) -> HostWindowController {
        let controller = HostWindowController(
            window, size: size, opened: opened, predecessor: closing.last { $0.address == window.address }, session: session
        ) { [weak self] controller in
            self?.closed(controller)
        }
        open.append(controller)
        changed()
        startWatching()
        return controller
    }

    private func closed(_ controller: HostWindowController) {
        open.removeAll { $0 === controller }
        changed()
        guard controller.isBusy else { return }
        closing.append(controller)
        Task { [weak self] in
            await controller.idle()
            self?.closing.removeAll { $0 === controller }
        }
    }

    private func changed() {
        presented = open.map(\.address)
        onChange?()
    }

    private func show(_ controller: HostWindowController) {
        NSApp.activate()
        controller.window.makeKeyAndOrderFront(nil)
    }

    /// At the Host window's size where the screen allows: in the middle of `parent`, or of the screen with the pointer.
    private func place(_ window: NSWindow, over parent: NSWindow?) {
        let pointer = NSEvent.mouseLocation
        let screen = parent?.screen ?? NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        var frame = window.frame.fitted(into: area)
        let centre = parent.map { NSPoint(x: $0.frame.midX, y: $0.frame.midY) } ?? NSPoint(x: area.midX, y: area.midY)
        // Windows of one place do not hide each other.
        let step = parent == nil ? CGFloat(open.count - 1) * 24 : 0
        frame.origin = NSPoint(x: centre.x - frame.width / 2 + step, y: centre.y - frame.height / 2 - step)
        window.setFrame(frame.fitted(into: area), display: false)
    }

    /// Watches the connection while there are windows: the session's state and, for a lost stream, a new media connection.
    private func startWatching() {
        guard watch == nil else { return }
        watch = Task { [weak self] in
            while let self, !open.isEmpty {
                open.forEach { $0.checkConnection() }
                try? await Task.sleep(for: .milliseconds(250))
            }
            self?.watch = nil
        }
    }
}

/// The main menu: what stays with macOS in a Host window. A Host window takes the other combinations before the menu does.
@MainActor
private final class HostMenu: NSObject {
    private let giveBackAll: () -> Void

    init(giveBackAll: @escaping () -> Void) {
        self.giveBackAll = giveBackAll
        super.init()
        let application = NSMenu()
        application.addItem(withTitle: "Hide Diarchy Windows", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = application.addItem(
            withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        application.addItem(.separator())
        application.addItem(withTitle: "Give All Windows Back", action: #selector(quit), keyEquivalent: "q").target = self

        let windows = NSMenu(title: "Window")
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windows.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let bar = NSMenu()
        for menu in [application, windows] {
            bar.addItem(withTitle: menu.title, action: nil, keyEquivalent: "").submenu = menu
        }
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windows
    }

    @objc private func quit() { giveBackAll() }
}
