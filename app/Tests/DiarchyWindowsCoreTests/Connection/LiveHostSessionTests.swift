import Foundation
import Testing
import os

@testable import DiarchyWindowsCore

@MainActor
private final class Screens {
    var list = [MacScreen(width: 1470, height: 956, scale: 2)]
}

/// Collects one subscription to the session's events.
@MainActor
private final class Events {
    var all: [HostWindowEvent] = []
    var finished = false

    init(_ session: LiveHostSession) {
        let stream = session.events()
        Task {
            for await event in stream { all.append(event) }
            finished = true
        }
    }
}

/// One at a time: each test starts real programs, and all of them at once slow a small machine down for the tests that
/// measure time.
@MainActor @Suite(.serialized)
struct LiveHostSessionTests {
    private let screens = Screens()

    private func session(_ host: FakeHostPrograms, _ timing: LinkTiming = .fast) -> LiveHostSession {
        LiveHostSession(commands: host.commands, screens: { [screens] in screens.list }, timing: timing)
    }

    private func ready(_ host: FakeHostPrograms, _ timing: LinkTiming = .fast) async throws -> LiveHostSession {
        let session = session(host, timing)
        session.start()
        try await FakeHostPrograms.until { session.state == .ready && session.windows.count == 2 }
        return session
    }

    private func placement(_ address: String, _ width: Int = 500, _ height: Int = 350) -> Placement {
        Placement(
            address: address, toplevel: "18" + address, output: "DIARCHY-W2", x: -500, y: -9000, width: width,
            height: height, scale: 2)
    }

    @Test func itIsReadyOnlyWhenBothChannelsHaveGreeted() async throws {
        let host = try FakeHostPrograms(media: "late")
        let session = session(host)
        session.start()
        try await FakeHostPrograms.until { session.windows.map(\.address) == ["0xa", "0xb"] }
        #expect(session.state == .connecting)
        #expect(host.entries("control", "hello").first?[2...] == [#"[{"height":956,"scale":2,"width":1470}]"#, "1"])
        try Data().write(to: host.file("greet"))
        try await FakeHostPrograms.until { session.state == .ready }
        try await FakeHostPrograms.until { host.entries("control", "ping").count >= 2 }
        await session.stop()
        #expect((host.processes("control") + host.processes("media")).allSatisfy { !FakeHostPrograms.isRunning($0) })
    }

    /// Whoever sees `ready` judges by the list which of its windows still exist.
    @Test func itIsNotReadyBeforeTheWindowsAreKnown() async throws {
        let host = try FakeHostPrograms(control: "slow-list")
        let session = session(host)
        session.start()
        try await FakeHostPrograms.until { session.state == .ready }
        #expect(session.windows.count == 2)
        await session.stop()
    }

    @Test func aProgramThatCannotStartIsTheReason() async throws {
        let session = LiveHostSession(
            commands: HostCommands(control: ["/nonexistent/diarchy-ssh"], media: ["/nonexistent/diarchy-ssh"]),
            screens: { [] }, timing: .fast)
        session.start()
        try await FakeHostPrograms.until {
            guard case .unavailable(let reason) = session.state else { return false }
            return reason.hasPrefix("Cannot start the connection")
        }
        await session.stop()
    }

    @Test func aLockedOrStreamingHostSaysSo() async throws {
        let host = try FakeHostPrograms(control: "locked")
        let session = session(host)
        session.start()
        try await FakeHostPrograms.until { session.state == .locked }
        _ = try await session.resize("0xa", width: 500, height: 350, scale: 2)
        try await session.jump(to: "do:stream")
        try await FakeHostPrograms.until { session.state == .suspended }
        await session.stop()
    }

    @Test func answersMayComeInAnyOrder() async throws {
        let host = try FakeHostPrograms()
        let session = try await ready(host)
        let slow = Task { try await session.take("0xslow", width: 500, height: 350, scale: 2) }
        try await FakeHostPrograms.until { host.entries("control", "take").count == 1 }
        #expect(try await session.resize("0xa", width: 640, height: 480, scale: 2) == placement("0xa", 640, 480))
        #expect(try await slow.value == placement("0xslow"))
        try await session.give("0xa")
        #expect(host.entries("control", "give").first?[2] == "0xa")
        #expect(await session.icon(for: "foot", size: 64) == Data("icon 64".utf8))
        #expect(await session.icon(for: "unknown", size: 64) == nil)
        await session.stop()
    }

    @Test func refusalsAndSilentRequestsFail() async throws {
        let host = try FakeHostPrograms()
        var timing = LinkTiming.fast
        timing.requestLimit = .seconds(1)
        let session = session(host, timing)
        await #expect(throws: HostRequestError.disconnected) { try await session.give("0xa") }
        session.start()
        try await FakeHostPrograms.until { session.state == .ready }
        await #expect(throws: HostRequestError(code: "locked", message: "Unlock the host first")) {
            try await session.take("0xlocked", width: 500, height: 350, scale: 2)
        }
        await #expect(throws: HostRequestError.timedOut) {
            try await session.take("0xmute", width: 500, height: 350, scale: 2)
        }
        #expect(session.state == .ready)
        await session.stop()
    }

    @Test func picturesBelongToWindowsThatExist() async throws {
        let host = try FakeHostPrograms()
        let session = try await ready(host)
        try await session.refreshPictures(of: nil, width: 160)
        #expect(
            session.pictures == [
                "0xa": WindowPicture(jpeg: Data("0xa".utf8), width: 160, height: 90),
                "0xb": WindowPicture(jpeg: Data("0xb".utf8), width: 160, height: 90),
            ])
        try await session.jump(to: "do:close-b")
        try await FakeHostPrograms.until { session.windows.count == 1 }
        #expect(Set(session.pictures.keys) == ["0xa"])
        try await session.refreshPictures(of: ["0xa"], width: 200)
        #expect(session.pictures["0xa"]?.width == 200)
        #expect(host.entries("control", "thumbnails").last?.last == "0xa")
        await session.stop()
    }

    @Test func eventsReachEverySubscriber() async throws {
        let host = try FakeHostPrograms()
        let session = try await ready(host)
        let first = Events(session), second = Events(session)
        try await session.jump(to: "do:events")
        try await FakeHostPrograms.until { first.all.count == 4 && second.all.count == 4 }
        let opened = HostWindow(
            address: "0xc", toplevel: "180xc", applicationClass: "foot", title: "a title", workspace: "1",
            monitor: "eDP-1", width: 800, height: 600, focused: false, terminal: true, taken: false)
        let at = Placement(address: "0xc", toplevel: "180xc", output: "DIARCHY-W2", x: 1, y: 2, width: 3, height: 4, scale: 2)
        #expect(
            first.all == [
                .opened(opened, at, parent: "0xa"), .gone(address: "0xa", moved: true),
                .gone(address: "0xb", moved: false), .sendRequested(address: "0xc"),
            ])
        #expect(second.all == first.all)
        await session.stop()
        try await FakeHostPrograms.until { first.finished && second.finished }
    }

    @Test(arguments: ["do:die", "do:silent", "do:flood"])
    func aLostControlChannelComesBack(how: String) async throws {
        let host = try FakeHostPrograms()
        var timing = LinkTiming.fast
        if how == "do:silent" { timing.controlSilence = .seconds(1) }
        let session = try await ready(host, timing)
        let media = session.media.generation
        let inbox = OSAllocatedUnfairLock(initialState: [MediaMessage]())
        _ = session.media.open { message in inbox.withLock { $0.append(message) } }
        let gone = Task { try await session.take("0xmute", width: 500, height: 350, scale: 2) }
        try await FakeHostPrograms.until { host.entries("control", "take").count == 1 }
        _ = try? await session.jump(to: how)
        // The media channel goes too: the host has given its windows back.
        try await FakeHostPrograms.until { inbox.withLock { $0 } == [.close(reason: "disconnected")] }
        await #expect(throws: HostRequestError.self) { try await gone.value }
        try await FakeHostPrograms.until { session.state == .ready && session.media.generation > media }
        // Not how many were started: on a busy Mac a second without an answer can end a good connection too.
        #expect(host.processes("control").filter(FakeHostPrograms.isRunning).count == 1)
        #expect(!FakeHostPrograms.isRunning(host.processes("control")[0]))
        await session.stop()
    }

    @Test func theMediaChannelComesBackAlone() async throws {
        let host = try FakeHostPrograms()
        let session = try await ready(host)
        let media = session.media.generation
        let stream = session.media.open { _ in }
        session.media.send(.title("do:die"), on: stream)
        try await FakeHostPrograms.until { session.state == .ready && session.media.generation == media + 1 }
        #expect(host.entries("control", "hello").count == 1)
        #expect(session.windows.count == 2)
        await session.stop()
    }

    @Test(arguments: [("missing", "ok"), ("newer", "ok"), ("ok", "newer")])
    func aHostOutOfDateSaysSo(control: String, media: String) async throws {
        let host = try FakeHostPrograms(control: control, media: media)
        let session = session(host)
        session.start()
        try await FakeHostPrograms.until { session.state == .unavailable("Update Diarchy on the host") }
        // A minute passes before the next try, unless something changed.
        host.set(control: "ok", media: "ok")
        try await Task.sleep(for: .milliseconds(300))
        #expect(session.state == .unavailable("Update Diarchy on the host"))
        session.reconnectNow()
        try await FakeHostPrograms.until { session.state == .ready }
        await session.stop()
    }

    @Test(arguments: [
        (control: "refused", media: "ok", message: "diarchy-ssh: host key not confirmed."),
        (control: "ok", media: "missing", message: "diarchy-windows: the window engine is not built"),
    ])
    func theLastLineOfAFailedProgramIsTheReason(control: String, media: String, message: String) async throws {
        let host = try FakeHostPrograms(control: control, media: media)
        let session = session(host)
        session.start()
        try await FakeHostPrograms.until { session.state == .unavailable(message) }
        host.set(control: "ok", media: "ok")
        try await FakeHostPrograms.until { session.state == .ready }
        await session.stop()
    }

    @Test func aHangingAttemptIsDroppedToTryAtOnce() async throws {
        let host = try FakeHostPrograms(media: "hang")
        let session = session(host)
        session.start()
        try await FakeHostPrograms.until { session.windows.count == 2 && host.processes("media").count == 1 }
        host.set(media: "ok")
        session.reconnectNow()
        try await FakeHostPrograms.until { session.state == .ready }
        #expect(!FakeHostPrograms.isRunning(host.processes("media")[0]))
        await session.stop()
    }

    @Test func suspendWaitsUntilTheHostHasGivenEverythingBack() async throws {
        let host = try FakeHostPrograms(control: "slow")
        let session = try await ready(host)
        await session.suspend()
        #expect(host.entries("control", "gave-back").count == 1)
        #expect(session.state == .suspended)
        #expect(session.windows.isEmpty)
        await #expect(throws: HostRequestError.disconnected) { try await session.give("0xa") }
        session.reconnectNow()
        try await Task.sleep(for: .milliseconds(300))
        #expect(host.processes("control").count == 1)

        session.resume()
        try await FakeHostPrograms.until { session.state == .ready }
        await session.stop()
    }

    @Test func suspendDoesNotWaitForeverForAStuckHost() async throws {
        let host = try FakeHostPrograms(control: "stuck")
        var timing = LinkTiming.fast
        timing.goodbye = .milliseconds(500)
        let session = try await ready(host, timing)
        let began = ContinuousClock.now
        await session.suspend()
        #expect(ContinuousClock.now - began < .seconds(3))
        #expect(session.state == .suspended)
        #expect(!FakeHostPrograms.isRunning(host.processes("control")[0]))
    }

    @Test func resumeDuringSuspendConnectsAfterIt() async throws {
        let host = try FakeHostPrograms(control: "slow")
        let session = try await ready(host)
        let suspending = Task { await session.suspend() }
        try await FakeHostPrograms.until { !host.entries("control", "eof").isEmpty }
        session.resume()
        await suspending.value
        try await FakeHostPrograms.until { session.state == .ready }
        let log = host.log("control").map { $0[0] }
        #expect(log.firstIndex(of: "gave-back")! < log.lastIndex(of: "start")!)
        await session.stop()
    }

    @Test func nothingComesBackAfterStop() async throws {
        let host = try FakeHostPrograms()
        let session = try await ready(host)
        await session.stop()
        session.resume()
        session.reconnectNow()
        session.start()
        try await Task.sleep(for: .milliseconds(300))
        #expect(host.processes("control").count == 1)
        #expect(session.state == .suspended)
        #expect(Events(session).all.isEmpty)
    }

    @Test func changedScreensAreToldToTheHost() async throws {
        let host = try FakeHostPrograms()
        let session = try await ready(host)
        session.screensChanged()
        screens.list.append(MacScreen(width: 2560, height: 1440, scale: 1))
        session.screensChanged()
        try await FakeHostPrograms.until { host.entries("control", "hello").count == 2 }
        #expect(
            host.entries("control", "hello")[1][2]
                == #"[{"height":956,"scale":2,"width":1470},{"height":1440,"scale":1,"width":2560}]"#)
        #expect(session.state == .ready)
        await session.stop()
    }

    @Test func theWaitDoublesUpToHalfAMinute() {
        var backoff = Backoff(first: .milliseconds(500), last: .seconds(30))
        let waits = (0..<8).map { _ in backoff.next() }
        #expect(waits == [0.5, 1, 2, 4, 8, 16, 30, 30].map { Duration.seconds($0) })
        backoff.reset()
        #expect(backoff.next() == .milliseconds(500))
    }

    @Test func linesAreCutWhereverTheBytesBreak() {
        var reader = LineReader()
        #expect(reader.read(Data("{\"a\"".utf8)) == [])
        #expect(reader.read(Data(":1}\n{}\n{".utf8)) == [Data("{\"a\":1}".utf8), Data("{}".utf8)])
        #expect(reader.read(Data("}\n".utf8)) == [Data("{}".utf8)])
        #expect(reader.read(Data(count: LineReader.limit)) == [])
        #expect(reader.read(Data(count: 1)) == nil)
    }
}
