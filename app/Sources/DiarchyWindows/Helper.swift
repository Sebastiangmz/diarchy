import AppKit
import DiarchyCore
import DiarchyWindowsCore
import Network
import Observation

/// Puts the parts together: commands of Diarchy.app in, status out, and the events of the Mac that all parts care about.
/// Passing windows and dragging files are switched on and off apart.
@MainActor
final class Helper {
    private let session: LiveHostSession
    private let macWindows: LiveMacWindows
    private let hostWindows: HostWindowCoordinator
    private let overview: OverviewController
    private let drags: FileDragController
    private let path = NWPathMonitor()
    private var lastStatus: WindowsHelperStatus?
    /// Window passing is on.
    private var windows = false
    /// It was switched off and the Host has nothing of ours any more. Diarchy.app starts a stream on this.
    private var windowsOff = false
    private var suspendedFor: String?
    private var shortcutRegistered = false
    private var shortcutProblem = ""
    private var retry: Timer?
    private var stopping = false

    /// `files`: the program on the Host for the files channel, as arguments for a process on this Mac.
    init(commands: HostCommands, files: [String]) {
        session = LiveHostSession(commands: commands, screens: Self.screens)
        macWindows = LiveMacWindows(media: session.media)
        hostWindows = HostWindowCoordinator(session: session)
        overview = OverviewController(session: session, mac: macWindows, presenter: hostWindows, pointer: EdgePointer())
        drags = FileDragController(channel: LiveFileChannel(arguments: files), maker: FileTransfers()) { Self.write($0) }
    }

    func start() {
        hostWindows.onChange = { [weak self] in self?.showInDock() }
        overview.onHide = { [weak self] in self?.showInDock() }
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

    /// Taken only once windows are wanted, so that a helper for files alone leaves the shortcut to others.
    private func registerShortcut() {
        do throws(HotKeyError) {
            try HotKey.register { [weak self] in self?.toggleOverview() }
            shortcutRegistered = true
            shortcutProblem = ""
        } catch {
            shortcutProblem = error.message
        }
    }

    private func toggleOverview() {
        if windows { overview.toggle() }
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
        drags.readPermissions()
        if windows, !shortcutProblem.isEmpty { registerShortcut() }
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
        case .overview: toggleOverview()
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
            if windows { session.resume() }
        case .stopTransfer(let id): drags.stopTransfer(id)
        case .settings(let hostSide, let kvm, let windows, let files):
            let side = KVMSide(rawValue: hostSide) ?? .left
            overview.hostSide = side
            overview.kvm = kvm
            drags.apply(hostSide: side, kvm: kvm, enabled: files)
            await passWindows(windows)
        }
    }

    private func passWindows(_ wanted: Bool) async {
        let were = windows
        windows = wanted
        if wanted {
            windowsOff = false
            if !shortcutRegistered { registerShortcut() }
            // The first word of Diarchy.app; a `suspend` can follow it at once. Later calls change nothing.
            if suspendedFor == nil { session.start() }
        } else {
            if were {
                if overview.isVisible { overview.toggle() }
                macWindows.stopAll()
                await hostWindows.giveBackAll()
                await session.suspend()
            }
            windowsOff = true
        }
        reportStatus()
    }

    func giveBackHostWindows() async { await hostWindows.giveBackAll() }

    func stop() async {
        guard !stopping else { return }
        stopping = true
        drags.shutdown()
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
            MainActor.assumeIsolated {
                self?.session.screensChanged()
                self?.drags.screensChanged()
            }
        }
        // Said when the list of programs that may control the Mac changes, also when one is taken off it.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.accessibility.api"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // The list is written a moment after the word about it.
                try? await Task.sleep(for: .seconds(1))
                self?.lookNow()
            }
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
        lookAgain(while: !status.canControl || windows && (!status.canRecordScreen || !status.shortcutProblem.isEmpty))
        guard status != lastStatus else { return }
        lastStatus = status
        Self.write(status)
    }

    /// One line for Diarchy.app: the status, or a notice.
    private static func write(_ value: some Encodable) {
        guard var line = try? JSONEncoder().encode(value) else { return }
        line.append(UInt8(ascii: "\n"))
        try? FileHandle.standardOutput.write(contentsOf: line)
    }

    private var status: WindowsHelperStatus {
        // Read also while windows are off: what is not read is not followed.
        let connection = session.state
        let (state, message): (WindowsHelperStatus.State, String) =
            if windowsOff {
                (.off, "")
            } else {
                switch connection {
                case .connecting: (.connecting, "")
                case .ready: (.ready, "")
                case .locked: (.locked, "")
                case .suspended: (.suspended, suspendedFor ?? "Streaming is running.")
                case .unavailable(let reason): (.unavailable, reason)
                }
            }
        // A window can be on the canvas without a window here: when taking or giving it back failed half way.
        let taken = Set(hostWindows.presented).union(session.windows.lazy.filter(\.taken).map(\.address))
        return WindowsHelperStatus(
            state: state, message: message, taken: taken.count, sent: macWindows.windows.count(where: \.sent),
            canRecordScreen: macWindows.canRecordScreen, canControl: FileDragController.mayControl(),
            shortcutProblem: windows ? shortcutProblem : "", files: drags.status)
    }

    private static func screens() -> [MacScreen] {
        NSScreen.screens.map {
            MacScreen(
                width: Int($0.frame.width), height: Int($0.frame.height), scale: Int($0.backingScaleFactor.rounded()))
        }
    }
}
