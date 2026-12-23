import CoreGraphics
import DiarchyWindowsCore
import Foundation

/// Lets a test hold a call open and answer it later, without sleeping.
@MainActor
final class Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private(set) var calls = 0

    func pass() async {
        calls += 1
        arrivals.forEach { $0.resume() }
        arrivals = []
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Returns once `count` calls have reached the gate.
    func reached(_ count: Int) async {
        while calls < count { await withCheckedContinuation { arrivals.append($0) } }
    }

    func open() {
        let waiting = waiters
        waiters = []
        waiting.forEach { $0.resume() }
    }
}

struct SilentMedia: MediaChannel {
    var generation: Int { 0 }
    var silence: Duration { .zero }
    func open(_ receive: @escaping @Sendable (MediaMessage) -> Void) -> UInt32 { 1 }
    func send(_ message: MediaMessage, on stream: UInt32) {}
    func close(_ stream: UInt32, reason: String) {}
}

@MainActor
final class FakeSession: HostSession {
    var state = HostSessionState.ready
    var windows: [HostWindow] = []
    var pictures: [String: WindowPicture] = [:]
    let media: any MediaChannel = SilentMedia()
    var calls: [String] = []
    var failure: HostRequestError?
    var jumpGate: Gate?
    var giveGate: Gate?
    var pictureGate: Gate?
    var pictureWidths: [Int] = []
    var icons: [String: Data] = [:]
    var iconGate: Gate?

    func events() -> AsyncStream<HostWindowEvent> { AsyncStream { $0.finish() } }

    func take(_ address: String, width: Int, height: Int, scale: Int) async throws(HostRequestError) -> Placement {
        throw HostRequestError(code: "internal", message: "the overview never takes by itself")
    }

    func resize(_ address: String, width: Int, height: Int, scale: Int) async throws(HostRequestError) -> Placement {
        throw HostRequestError(code: "internal", message: "the overview never resizes")
    }

    func give(_ address: String) async throws(HostRequestError) {
        calls.append("give \(address)")
        await giveGate?.pass()
        if let failure { throw failure }
    }

    func jump(to address: String) async throws(HostRequestError) {
        calls.append("jump \(address)")
        await jumpGate?.pass()
        if let failure { throw failure }
    }

    func refreshPictures(of addresses: [String]?, width: Int) async throws(HostRequestError) {
        pictureWidths.append(width)
        await pictureGate?.pass()
    }

    func icon(for applicationClass: String, size: Int) async -> Data? {
        calls.append("icon \(applicationClass)")
        await iconGate?.pass()
        return icons[applicationClass]
    }
}

@MainActor
final class FakeMac: MacWindowSource {
    var windows: [MacWindow] = []
    var pictures: [CGWindowID: CGImage] = [:]
    var canRecordScreen = true
    var canControl = true
    var calls: [String] = []
    var failure: HostRequestError?
    var sendGate: Gate?
    var refreshGate: Gate?
    var refreshes = 0

    func refresh(pictureWidth: Int) async {
        refreshes += 1
        await refreshGate?.pass()
    }

    func activate(_ id: CGWindowID) { calls.append("activate \(id)") }

    func send(_ id: CGWindowID) async throws(HostRequestError) {
        calls.append("send \(id)")
        await sendGate?.pass()
        if let failure { throw failure }
        if let index = windows.firstIndex(where: { $0.id == id }) { windows[index].sent = true }
    }

    func stopSending(_ id: CGWindowID) { calls.append("stopSending \(id)") }
}

@MainActor
final class FakePresenter: HostWindowPresenter {
    var presented: [String] = []
    var calls: [String] = []

    func bringToMac(_ window: HostWindow) { calls.append("bringToMac \(window.address)") }
    func giveBack(_ address: String) { calls.append("giveBack \(address)") }
    func giveBackAll() async { calls.append("giveBackAll") }
    func focus(_ address: String) { calls.append("focus \(address)") }
}

@MainActor
final class FakePointer: HostPointer {
    var crossings: [Side] = []
    func crossToHost(side: Side) { crossings.append(side) }
}

func hostWindow(
    _ address: String, _ title: String = "", app: String = "foot", workspace: String = "1", taken: Bool = false,
    focused: Bool = false
) -> HostWindow {
    HostWindow(
        address: address, toplevel: "t\(address)", applicationClass: app, title: title, workspace: workspace, monitor: "eDP-1",
        width: 800, height: 600, focused: focused, terminal: false, taken: taken)
}

func macWindow(_ id: CGWindowID, _ title: String = "", app: String = "Notes", sent: Bool = false) -> MacWindow {
    MacWindow(
        id: id, pid: 100, app: app, bundleID: "example.\(app)", title: title,
        frame: CGRect(x: 0, y: 0, width: 800, height: 600), terminal: false, sent: sent)
}
