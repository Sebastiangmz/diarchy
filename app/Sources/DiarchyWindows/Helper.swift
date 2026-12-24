import AppKit
import DiarchyCore
import DiarchyWindowsCore
import Network
import Observation

/// Puts the parts together: commands of Diarchy.app in, status out, and the events of the Mac that all parts care about.
@MainActor
final class Helper {
    private let session: LiveHostSession
    private let macWindows: LiveMacWindows
    private let hostWindows: HostWindowCoordinator
    private let overview: OverviewController
    private let path = NWPathMonitor()
    private var lastStatus: WindowsHelperStatus?
    private var suspendedFor: String?
    private var shortcutProblem = ""
    private var retry: Timer?
    private var stopping = false

    init(commands: HostCommands) {
        session = LiveHostSession(commands: commands, screens: Self.screens)
        macWindows = LiveMacWindows(media: session.media)
        hostWindows = HostWindowCoordinator(session: session)
        overview = OverviewController(session: session, mac: macWindows, presenter: hostWindows, pointer: EdgePointer())
    }

    func start() {
        hostWindows.onChange = { [weak self] in self?.showInDock() }
        overview.onHide = { [weak self] in self?.showInDock() }
        registerShortcut()
        followStatus()
        followTheMac()
        readCommands()
    }

    /// A regular application only while it has windows: then it is in the Dock and in Command-Tab. Leaving them takes the
    /// keyboard from the overview, which would close it, so that waits until it is closed.
    private func showInDock() {
        if !hostWindows.presented.isEmpty {
            NSApp.setActivationPolicy(.regular)
        } else if !overview.isVisible {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func registerShortcut() {
        do throws(HotKeyError) {
            try HotKey.register { [overview] in overview.toggle() }
            shortcutProblem = ""
        } catch {
            shortcutProblem = error.message
        }
    }

    /// A permission is granted, and a shortcut given up by another program, without an event: looks again while one is missing.
    private func lookAgain(while missing: Bool) {
        guard missing else {
            retry?.invalidate()
            retry = nil
            return
        }
        guard retry == nil else { return }
        retry = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.lookNow() }
        }
    }

    private func lookNow() {
        macWindows.readPermissions()
        if !shortcutProblem.isEmpty { registerShortcut() }
        reportStatus()
    }

    private func readCommands() {
        Task { [weak self] in
            do {
                for try await line in FileHandle.standardInput.bytes.lines {
                    guard let command = try? JSONDecoder().decode(WindowsHelperCommand.self, from: Data(line.utf8)) else { continue }
                    await self?.perform(command)
                }
            } catch {}
            await self?.stop()
            exit(0)
        }
    }

    private func perform(_ command: WindowsHelperCommand) async {
        switch command {
        case .overview: overview.toggle()
        case .giveBackAll:
            macWindows.stopAll()
            await hostWindows.giveBackAll()
        case .suspend(let reason):
            suspendedFor = reason
            macWindows.stopAll()
            await hostWindows.giveBackAll()
            await session.suspend()
        case .resume:
            suspendedFor = nil
            session.resume()
        case .stopTransfer: break
        case .settings(let hostSide, let kvm, _, _):
            overview.hostSide = KVMSide(rawValue: hostSide) ?? .left
            overview.kvm = kvm
            // The first word of Diarchy.app; a `suspend` can follow it at once. Later calls change nothing.
            if suspendedFor == nil { session.start() }
        }
    }

    func giveBackHostWindows() async { await hostWindows.giveBackAll() }

    func stop() async {
        guard !stopping else { return }
        stopping = true
        macWindows.stopAll()
        await hostWindows.giveBackAll()
        await session.stop()
    }

    private func followTheMac() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.session.reconnectNow() }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.session.screensChanged() }
        }
        path.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.session.reconnectNow() }
        }
        path.start(queue: DispatchQueue(label: "dev.sebastiangmz.diarchy.windows.network-path"))
    }

    /// Reports the status now and after each change of what it is made of.
    private func followStatus() {
        withObservationTracking {
            _ = status
        } onChange: { [weak self] in
            Task { @MainActor in self?.followStatus() }
        }
        reportStatus()
    }

    private func reportStatus() {
        let status = status
        lookAgain(while: !status.canRecordScreen || !status.canControl || !status.shortcutProblem.isEmpty)
        guard status != lastStatus else { return }
        lastStatus = status
        guard var line = try? JSONEncoder().encode(status) else { return }
        line.append(UInt8(ascii: "\n"))
        try? FileHandle.standardOutput.write(contentsOf: line)
    }

    private var status: WindowsHelperStatus {
        let (state, message): (WindowsHelperStatus.State, String) =
            switch session.state {
            case .connecting: (.connecting, "")
            case .ready: (.ready, "")
            case .locked: (.locked, "")
            case .suspended: (.suspended, suspendedFor ?? "Streaming is running.")
            case .unavailable(let reason): (.unavailable, reason)
            }
        // A window can be on the canvas without a window here: when taking or giving it back failed half way.
        let taken = Set(hostWindows.presented).union(session.windows.lazy.filter(\.taken).map(\.address))
        return WindowsHelperStatus(
            state: state, message: message, taken: taken.count, sent: macWindows.windows.count(where: \.sent),
            canRecordScreen: macWindows.canRecordScreen, canControl: macWindows.canControl, shortcutProblem: shortcutProblem)
    }

    private static func screens() -> [MacScreen] {
        NSScreen.screens.map {
            MacScreen(
                width: Int($0.frame.width), height: Int($0.frame.height), scale: Int($0.backingScaleFactor.rounded()))
        }
    }
}
