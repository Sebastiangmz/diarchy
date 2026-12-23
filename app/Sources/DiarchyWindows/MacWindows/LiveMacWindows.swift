import AppKit
import Carbon.HIToolbox
import DiarchyCore
import DiarchyWindowsCore
import Observation
@preconcurrency import ScreenCaptureKit

/// The Mac's own windows: their list and pictures, and the ones shown on the Host.
@MainActor @Observable
final class LiveMacWindows: MacWindowSource {
    private(set) var windows: [MacWindow] = []
    private(set) var pictures: [CGWindowID: CGImage] = [:]
    private(set) var canRecordScreen = CGPreflightScreenCaptureAccess()
    private(set) var canControl = AXIsProcessTrusted()
    private static let sendLimit = 8
    private static let picturesAtOnce = 4

    @ObservationIgnored private let media: any MediaChannel
    @ObservationIgnored private let inputQueue = InputQueue()
    @ObservationIgnored private var sending: [CGWindowID: SentWindow] = [:]
    @ObservationIgnored private var covers: [CGWindowID: WindowCover] = [:]
    /// The sent windows as last listed: they stay listed while they are on another Space.
    @ObservationIgnored private var sentWindows: [CGWindowID: MacWindow] = [:]

    init(media: any MediaChannel) {
        self.media = media
        // Never removed: this object lives as long as the program.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.sending.values.forEach { $0.spaceChanged() } }
        }
        list()
    }

    /// Both can change in System Settings at any time, without an event.
    func readPermissions() {
        canRecordScreen = CGPreflightScreenCaptureAccess()
        canControl = AXIsProcessTrusted()
    }

    func refresh(pictureWidth: Int) async {
        readPermissions()
        list()
        // Asking ScreenCaptureKit without the permission would prompt for it.
        guard canRecordScreen, let content = await shareableContent() else {
            if !canRecordScreen { pictures = [:] }
            return
        }
        let shareable = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        let taken = await withTaskGroup(of: (CGWindowID, CGImage?).self) { group in
            var waiting = windows.compactMap { shareable[$0.id] }.makeIterator()
            func addNext() {
                guard let window = waiting.next() else { return }
                // Made here and used by one task only.
                nonisolated(unsafe) let filter = SCContentFilter(desktopIndependentWindow: window)
                nonisolated(unsafe) let configuration = Self.screenshot(of: filter, width: pictureWidth)
                let id = window.windowID
                group.addTask {
                    let image = try? await SCScreenshotManager.captureImage(
                        contentFilter: filter, configuration: configuration)
                    return (id, image)
                }
            }
            for _ in 0..<Self.picturesAtOnce { addNext() }
            var taken: [CGWindowID: CGImage] = [:]
            for await (id, image) in group {
                taken[id] = image
                addNext()
            }
            return taken
        }
        // A window whose picture failed this time keeps the last one.
        let listed = Set(windows.map(\.id))
        pictures = pictures.filter { listed.contains($0.key) }.merging(taken) { _, new in new }
    }

    func activate(_ id: CGWindowID) {
        guard let window = windows.first(where: { $0.id == id }),
            let application = NSRunningApplication(processIdentifier: window.pid)
        else { return }
        NSApplication.shared.yieldActivation(to: application)
        if canControl { AXWindows(pid: window.pid).activate(id) } else { application.activate() }
    }

    func send(_ id: CGWindowID) async throws(HostRequestError) {
        guard CGPreflightScreenCaptureAccess() else {
            throw HostRequestError(
                code: "usage", message: "Allow Diarchy under Screen & System Audio Recording in System Settings.")
        }
        guard AXIsProcessTrusted() else {
            let permission = ControlPermission.current
            throw HostRequestError(
                code: "usage", message: "System Settings › \(permission.page): \(permission.steps)")
        }
        // Since 27.3 a program can be trusted for chosen applications only, and then macOS drops every event it posts.
        guard CGPreflightPostEventAccess() else {
            throw HostRequestError(
                code: "usage",
                message: "Diarchy may control chosen apps only. Remove it under \(ControlPermission.current.page), "
                    + "then add it again with Bypass System Protections.")
        }
        guard InputTarget.isSupported else {
            throw HostRequestError(
                code: "usage", message: "Diarchy cannot click in apps on this version of macOS. Update Diarchy.")
        }
        guard sending[id] == nil else { return }
        guard sending.count < Self.sendLimit else {
            throw HostRequestError(
                code: "usage", message: "\(Self.sendLimit) windows are on the host already. Stop sending one first.")
        }
        let gone = HostRequestError(code: "not_found", message: "That window is not open any more.")
        list()
        guard var window = windows.first(where: { $0.id == id }) else { throw gone }
        guard let content = await shareableContent(), let shareable = content.windows.first(where: { $0.windowID == id })
        else { throw gone }
        // Another call can have come while the content was read.
        guard sending[id] == nil, sending.count < Self.sendLimit else { return }
        let scale = Self.scale(at: window.frame)
        let input = InputTarget(
            shared: inputQueue, media: media, window: id, pid: window.pid, terminal: window.terminal,
            iso: KBGetLayoutType(Int16(LMGetKbdType())) == UInt32(kKeyboardISO), repeatDelay: NSEvent.keyRepeatDelay,
            repeatInterval: NSEvent.keyRepeatInterval, doubleClickInterval: NSEvent.doubleClickInterval
        ) { [weak self] in
            Self.onMain { self?.covers[id]?.hostRaises() }
        }
        let sent = SentWindow(
            window: window, filter: SCContentFilter(desktopIndependentWindow: shareable), scale: scale, media: media,
            inputQueue: inputQueue, input: input,
            hostShows: { [weak self] shows in Self.onMain { self?.covers[id]?.host(shows: shows) } }
        ) { [weak self] ended in
            Task { @MainActor in self?.forget(ended) }
        }
        sending[id] = sent
        AXWindows.meet(window.pid)
        do {
            try await sent.start()
        } catch {
            forget(sent)
            throw error
        }
        // It can have ended meanwhile.
        guard sending[id] === sent else { return }
        window.sent = true
        sentWindows[id] = window
        covers[id] = WindowCover(over: window) { [weak self] in
            self?.stopSending(id)
            self?.activate(id)
        }
        list()
    }

    func stopSending(_ id: CGWindowID) {
        guard let sent = sending[id] else { return }
        sent.stop()
        forget(sent)
    }

    func stopAll() {
        for id in Array(sending.keys) { stopSending(id) }
    }

    /// The same window can be on its way again by the time an ended sending is reported.
    private func forget(_ sent: SentWindow) {
        guard sending[sent.id] === sent else { return }
        sending[sent.id] = nil
        sentWindows[sent.id] = nil
        covers.removeValue(forKey: sent.id)?.close()
        list()
    }

    /// In the order of the calls.
    private nonisolated static func onMain(_ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated(work) }
    }

    private func list() {
        var owners: [pid_t: WindowOwner] = [:]
        var listed = MacWindowRules.windows(WindowList.onScreen(), ownPID: getpid(), canRecord: canRecordScreen) { pid in
            if let owner = owners[pid] { return owner }
            owners[pid] = Self.owner(of: pid)
            return owners[pid]
        }
        for index in listed.indices where sentWindows[listed[index].id] != nil {
            listed[index].sent = true
            sentWindows[listed[index].id] = listed[index]
        }
        let present = Set(listed.map(\.id))
        listed += sentWindows.values.filter { !present.contains($0.id) }.sorted { $0.id < $1.id }
        windows = listed
    }

    private func shareableContent() async -> SCShareableContent? {
        try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    }

    private static func owner(of pid: pid_t) -> WindowOwner? {
        guard let application = NSRunningApplication(processIdentifier: pid) else { return nil }
        let policy: WindowOwner.Policy =
            switch application.activationPolicy {
            case .regular: .regular
            case .accessory: .accessory
            default: .background
            }
        return WindowOwner(bundleID: application.bundleIdentifier ?? "", policy: policy)
    }

    private nonisolated static func screenshot(of filter: SCContentFilter, width: Int) -> SCStreamConfiguration {
        let full = filter.contentRect.width * CGFloat(filter.pointPixelScale)
        let factor = min(1, CGFloat(width) / full) * CGFloat(filter.pointPixelScale)
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(filter.contentRect.width * factor))
        configuration.height = max(1, Int(filter.contentRect.height * factor))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        return configuration
    }

    /// Pixels for each point on the screen that shows most of the window.
    private static func scale(at frame: CGRect) -> Int {
        var displays = [CGDirectDisplayID](repeating: 0, count: 8)
        var count: UInt32 = 0
        CGGetDisplaysWithRect(frame, UInt32(displays.count), &displays, &count)
        func overlap(_ display: CGDirectDisplayID) -> CGFloat {
            let part = CGDisplayBounds(display).intersection(frame)
            return part.width * part.height
        }
        guard let display = displays.prefix(Int(count)).max(by: { overlap($0) < overlap($1) }),
            let mode = CGDisplayCopyDisplayMode(display), mode.width > 0
        else { return 1 }
        return mode.pixelWidth > mode.width ? 2 : 1
    }
}
