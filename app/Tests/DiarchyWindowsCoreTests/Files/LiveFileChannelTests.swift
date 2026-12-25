import Foundation
import Testing

@testable import DiarchyWindowsCore

/// `diarchy-files channel` of a Host, played by Python on this Mac. `mode` says how the next connection behaves; `log`
/// has what each got.
private struct FakeFileService {
    let directory: URL
    let arguments: [String]

    init(_ mode: String) throws {
        directory = try Scratch.make()
        let program = directory.appendingPathComponent("files.py")
        try Self.program.write(to: program, atomically: true, encoding: .utf8)
        // The interpreter that the other fake programs use.
        arguments = [try FakeHostPrograms().commands.control[0], program.path]
        set(mode)
    }

    func set(_ mode: String) {
        try? mode.write(to: directory.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
    }

    /// Lets a program that holds read what was sent to it.
    func go() { _ = FileManager.default.createFile(atPath: directory.appendingPathComponent("go").path, contents: nil) }

    var log: [String] {
        let text = (try? String(contentsOf: directory.appendingPathComponent("log"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    var starts: [(pid: pid_t, at: Double)] {
        log.compactMap { line in
            let words = line.split(separator: " ")
            return words.first == "start" ? (pid_t(words[1])!, Double(words[2])!) : nil
        }
    }

    /// The frames it read: type, stream and payload.
    var frames: [String] { log.filter { !$0.hasPrefix("start") && $0 != "eof" } }

    private static let program = #"""
        import os, struct, sys, time

        directory = os.path.dirname(os.path.abspath(__file__))
        def log(*words):
            with open(os.path.join(directory, "log"), "a") as file:
                file.write(" ".join(str(word) for word in words) + "\n")

        def send(kind, stream, payload=b""):
            sys.stdout.buffer.write(struct.pack(">IBI", len(payload), ord(kind), stream) + payload)
            sys.stdout.buffer.flush()

        def read(count):
            data = sys.stdin.buffer.read(count)
            if len(data) < count:
                log("eof")
                sys.exit(0)
            return data

        def entry(number, folder, name):
            return struct.pack(">IIBBQqH", number, folder, 0, 0, 0, 0, len(name)) + name

        mode = open(os.path.join(directory, "mode")).read()
        log("start", os.getpid(), time.time())
        if mode == "missing":
            sys.exit(127)
        if mode == "service":
            print("diarchy-files: the service does not run", file=sys.stderr)
            sys.exit(69)
        if mode == "hang":
            time.sleep(60)
        send("H", 0, struct.pack(">H", 2 if mode == "newer" else 1) + b"test")
        if mode == "talk":
            send("O", 2, b"\x00" + entry(1, 0, b"a"))
            send("?", 2, b"from a later version")
            send("E", 2, entry(2, 1, b"b"))
            send("D", 2, struct.pack(">IQ", 2, 0) + b"data")
            send("E", 4, entry(1, 0, b"../up"))
            send("O", 6, b"\x00" + entry(1, 0, b".."))
            send("F", 2, struct.pack(">IB", 2, 1))
            send("P", 0, b"12345678")
            send("T", 1)
        if mode == "hold":
            while not os.path.exists(os.path.join(directory, "go")):
                time.sleep(0.01)

        while True:
            size, kind, stream = struct.unpack(">IBI", read(9))
            payload = read(size)
            kind = chr(kind)
            if kind == "D":
                log(kind, stream, struct.unpack(">Q", payload[4:12])[0])
            elif kind != "P" or mode == "mute":
                log(kind, stream, payload[:12].hex() or "-")
            if mode == "mute":
                continue
            if kind == "P":
                send("p", 0, payload)
            if mode == "die" and kind == "B":
                sys.exit(1)
        """#
}

/// What the channel told, in order.
@MainActor
private final class Listener {
    var states: [FileChannelState] = []
    var messages: [(FileMessage, UInt32)] = []

    init(_ channel: LiveFileChannel) {
        channel.onState = { [unowned self] in
            MainActor.preconditionIsolated()
            states.append($0)
        }
        channel.onMessage = { [unowned self] in
            MainActor.preconditionIsolated()
            messages.append(($0, $1))
        }
    }
}

/// One at a time, like `LiveHostSessionTests`.
@MainActor @Suite(.serialized)
struct LiveFileChannelTests {
    private func stop(_ channel: LiveFileChannel, _ service: FakeFileService) async throws {
        channel.stop()
        try await FakeHostPrograms.until { service.starts.allSatisfy { !FakeHostPrograms.isRunning($0.pid) } }
    }

    @Test func itGreetsAndHandsOnEveryMessageInOrder() async throws {
        let service = try FakeFileService("talk")
        let channel = LiveFileChannel(arguments: service.arguments, timing: .fast)
        let listener = Listener(channel)
        #expect(channel.state == .stopped)
        channel.start()
        try await FakeHostPrograms.until { listener.messages.last?.0 == .taken }
        #expect(listener.states == [.connecting, .ready])
        let entry = FileEntry(
            number: 1, folder: 0, isFolder: false, executable: false, size: 0, modified: 0, name: "a")
        var child = entry
        (child.number, child.folder, child.name) = (2, 1, "b")
        let refused = FileMessage.stop(reason: "The host sent a file name that is not allowed.")
        #expect(listener.messages.map(\.1) == [2, 2, 2, 4, 6, 2, 1])
        #expect(
            listener.messages.map(\.0) == [
                .offer(.carry, [entry]), .entries([child]), .data(entry: 2, offset: 0, Data("data".utf8)), refused,
                refused, .fileEnd(entry: 2, complete: true), .taken,
            ])
        // The greeting is the first thing the Host reads; it hears of the two refused transfers and gets its pong.
        try await FakeHostPrograms.until { service.frames.filter { !$0.hasPrefix("H") }.count == 3 }
        #expect(service.frames.first?.hasPrefix("H 0 0001") == true)
        #expect(service.frames.contains("p 0 3132333435363738"))
        #expect(service.frames.filter { $0.hasPrefix("X") }.map { $0.prefix(3) } == ["X 4", "X 6"])
        try await stop(channel, service)
        #expect(listener.states == [.connecting, .ready, .stopped])
    }

    @Test(arguments: [
        ("missing", "Update Diarchy on the host"),
        ("newer", "Update Diarchy on the host"),
        ("service", "The file service is not running on the host. Install on the host again."),
        ("hang", "The host did not answer. Check that it is on."),
    ])
    func aHostThatCannotServeSaysWhy(_ mode: String, _ reason: String) async throws {
        let service = try FakeFileService(mode)
        var timing = LinkTiming.fast
        if mode == "hang" { timing.connectLimit = .milliseconds(500) }
        let channel = LiveFileChannel(arguments: service.arguments, timing: timing)
        let listener = Listener(channel)
        channel.start()
        try await FakeHostPrograms.until { listener.states.count == 2 }
        #expect(listener.states == [.connecting, .unavailable(reason)])
        try await stop(channel, service)
    }

    @Test func itWaitsLongerAfterEachFailureAndAMinuteForAnUpdate() async throws {
        let service = try FakeFileService("service")
        var timing = LinkTiming.fast
        timing.firstRetry = .milliseconds(200)
        timing.lastRetry = .seconds(5)
        let channel = LiveFileChannel(arguments: service.arguments, timing: timing)
        channel.start()
        try await FakeHostPrograms.until { service.starts.count == 4 }
        let at = service.starts.map(\.at)
        #expect(at[1] - at[0] > 0.2 && at[2] - at[1] > 0.4 && at[3] - at[2] > 0.8)
        try await stop(channel, service)

        let old = try FakeFileService("missing")
        let other = LiveFileChannel(arguments: old.arguments, timing: timing)
        other.start()
        try await Task.sleep(for: .seconds(1))
        #expect(old.starts.count == 1)
        try await stop(other, old)
    }

    @Test func aConnectionThatEndsOrFallsSilentIsMadeAgain() async throws {
        let service = try FakeFileService("die")
        var timing = LinkTiming.fast
        timing.controlSilence = .milliseconds(700)
        let channel = LiveFileChannel(arguments: service.arguments, timing: timing)
        let listener = Listener(channel)
        channel.start()
        try await FakeHostPrograms.until { channel.state == .ready }
        let first = channel.newStream()
        service.set("mute")
        channel.send(.hand(down: true), on: 0)
        try await FakeHostPrograms.until { channel.state == .connecting }
        // Thrown away: there is no connection.
        channel.send(.back, on: first)
        try await FakeHostPrograms.until { channel.state == .ready }
        service.set("ok")
        // The second one says nothing but its greeting.
        try await FakeHostPrograms.until { service.starts.count == 3 && channel.state == .ready }
        #expect(listener.states == [.connecting, .ready, .connecting, .ready, .connecting, .ready])
        #expect(!service.frames.contains { $0.hasPrefix("V") })
        let second = channel.newStream()
        #expect(first % 2 == 1 && second % 2 == 1 && second > first)
        try await stop(channel, service)

        channel.start()
        try await FakeHostPrograms.until { channel.state == .ready }
        try await stop(channel, service)
    }

    /// A message that the hand waits for passes the data, an `F` never passes its data, and `X` takes the data of its
    /// stream with it.
    @Test func dataAndTheEndsOfFilesWaitBehindEverythingElse() async throws {
        let service = try FakeFileService("hold")
        let channel = LiveFileChannel(arguments: service.arguments, timing: .fast)
        channel.start()
        try await FakeHostPrograms.until { channel.state == .ready }
        let sender = channel.sender
        // More than the pipe holds, so that it waits here while the Host does not read.
        func data(_ offset: Int) -> FileMessage {
            .data(entry: 1, offset: UInt64(offset), Data(count: FileLimits.piece))
        }
        for offset in 0..<8 { sender(data(offset), 1) }
        sender(.fileEnd(entry: 1, complete: true), 1)
        for offset in 0..<4 { sender(data(offset), 3) }
        sender(.fileEnd(entry: 1, complete: true), 3)
        channel.send(.entries([]), on: 3)
        channel.send(.hand(down: false), on: 0)
        channel.send(.stop(reason: "stopped"), on: 1)
        service.go()
        try await FakeHostPrograms.until { service.frames.contains("F 3 0000000101") }
        let frames = service.frames.filter { !$0.hasPrefix("H") }
        // What was on its way before the `X`: no more than the pipe and one write hold.
        let written = frames.prefix { $0.hasPrefix("D 1 ") }
        #expect(written.count <= 2)
        #expect(
            frames.dropFirst(written.count).map { String($0) } == [
                "E 3 -", "B 0 00", "X 1 73746f70706564", "D 3 0", "D 3 1", "D 3 2", "D 3 3", "F 3 0000000101",
            ])
        try await stop(channel, service)
    }
}
