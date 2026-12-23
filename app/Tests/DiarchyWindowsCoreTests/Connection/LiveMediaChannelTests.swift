import Foundation
import Testing
import os

@testable import DiarchyWindowsCore

/// What one stream received, and where.
private final class Inbox: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (messages: [MediaMessage](), onMain: false))

    var messages: [MediaMessage] { state.withLock { $0.messages } }
    var sawTheMainThread: Bool { state.withLock { $0.onMain } }

    var receive: @Sendable (MediaMessage) -> Void {
        { message in
            self.state.withLock {
                $0.messages.append(message)
                $0.onMain = $0.onMain || Thread.isMainThread
            }
        }
    }
}

/// One at a time, like `LiveHostSessionTests`.
@MainActor @Suite(.serialized)
struct LiveMediaChannelTests {
    private let channel = LiveMediaChannel()

    private func connect(_ host: FakeHostPrograms, _ timing: LinkTiming = .fast) async -> MediaLink {
        let link = channel.connect(host.commands.media, timing: timing)
        #expect(await link.greeting())
        return link
    }

    private func close(_ link: MediaLink) async {
        link.close()
        _ = await link.ended()
    }

    @Test func aStreamOpenedWithoutAConnectionIsOverAtOnce() async throws {
        let inbox = Inbox()
        let stream = channel.open(inbox.receive)
        channel.send(.keyFrameRequest, on: stream)
        try await FakeHostPrograms.until { !inbox.messages.isEmpty }
        #expect(inbox.messages == [.close(reason: "disconnected")])
    }

    /// Long enough for anything that each delivery adds to the stream to overflow the stack when it ends.
    @Test func messagesArriveInOrderOffTheMainThreadAndCloseIsTheLast() async throws {
        let host = try FakeHostPrograms()
        let link = await connect(host)
        let inbox = Inbox()
        let stream = channel.open(inbox.receive)
        channel.send(.title("do:pictures"), on: stream)
        try await FakeHostPrograms.until { inbox.messages.count == 20_001 }
        #expect(inbox.messages.prefix(20_000) == (1...20_000).map { .title(String($0)) }[...])
        guard case .video(let picture) = inbox.messages.last else { return #expect(Bool(false), "no picture") }
        #expect(picture.width == 640 && picture.isKeyFrame)

        channel.send(.title("do:close"), on: stream)
        try await FakeHostPrograms.until { inbox.messages.last == .close(reason: "closed") }
        channel.send(.keyFrameRequest, on: stream)
        // A second stream's answer proves that the host has read everything sent before it.
        let other = Inbox()
        channel.send(.title("do:close"), on: channel.open(other.receive))
        try await FakeHostPrograms.until { other.messages.last == .close(reason: "closed") }
        #expect(inbox.messages.suffix(2) == [.title("last"), .close(reason: "closed")])
        #expect(!host.entries("media", "frame").contains { $0[1] == "I" })
        #expect(!inbox.sawTheMainThread)
        await close(link)
    }

    @Test func aClosedStreamIsToldToTheHostAndHearsNothingMore() async throws {
        let host = try FakeHostPrograms()
        let link = await connect(host)
        let inbox = Inbox()
        let stream = channel.open(inbox.receive)
        channel.send(.title("do:pictures"), on: stream)
        channel.close(stream, reason: "closed")
        let after = inbox.messages
        let other = Inbox()
        let second = channel.open(other.receive)
        #expect(second > stream)
        channel.send(.title("do:close"), on: second)
        try await FakeHostPrograms.until { other.messages.last == .close(reason: "closed") }
        #expect(inbox.messages == after)
        #expect(host.entries("media", "frame").contains { $0[1] == "X" && $0[2] == String(stream) })
        await close(link)
    }

    @Test func aLostConnectionEndsEveryStreamAndTheNextOneIsNew() async throws {
        let host = try FakeHostPrograms()
        let first = await connect(host)
        #expect(channel.generation == 1)
        let one = Inbox(), two = Inbox()
        let numbers = [channel.open(one.receive), channel.open(two.receive)]
        channel.send(.title("do:die"), on: numbers[0])
        let end = await first.ended()
        #expect(end.greeted)
        try await FakeHostPrograms.until { !one.messages.isEmpty && !two.messages.isEmpty }
        #expect(one.messages == [.close(reason: "disconnected")])
        #expect(two.messages == [.close(reason: "disconnected")])

        let second = await connect(host)
        #expect(channel.generation == 2)
        #expect(!numbers.contains(channel.open(Inbox().receive)))
        await close(second)
        #expect(host.processes("media").allSatisfy { !FakeHostPrograms.isRunning($0) })
    }

    @Test func aPingOfTheHostIsAnswered() async throws {
        let host = try FakeHostPrograms()
        let link = await connect(host)
        channel.send(.title("do:ping"), on: channel.open(Inbox().receive))
        try await FakeHostPrograms.until {
            host.entries("media", "frame").contains { $0[1] == "p" && $0[3].hasPrefix("3132333435363738") }
        }
        await close(link)
    }

    /// Only the ping of the greeting, and then those for keys.
    private func quiet() -> LinkTiming {
        var timing = LinkTiming.fast
        timing.mediaPing = .seconds(60)
        timing.mediaSilence = .seconds(60)
        return timing
    }

    private func pings(_ host: FakeHostPrograms) -> Int {
        host.entries("media", "frame").filter { $0[1] == "P" }.count
    }

    /// The pings that still arrive once the Host has read everything sent so far.
    private func laterPings(_ host: FakeHostPrograms) async throws -> Int {
        let marker = channel.open(Inbox().receive)
        channel.send(.title("marker"), on: marker)
        try await FakeHostPrograms.until { host.entries("media", "frame").contains { $0[2] == String(marker) } }
        let before = pings(host)
        try await Task.sleep(for: .milliseconds(700))
        return pings(host) - before
    }

    /// The Host lets a key go after a second without a word, or a stalled network would leave it repeating.
    @Test func whileAKeyIsDownTheHostHearsFromTheMacOften() async throws {
        let host = try FakeHostPrograms()
        let link = await connect(host, quiet())
        let stream = channel.open(Inbox().receive)
        try await FakeHostPrograms.until { pings(host) == 1 }
        let pressed = ContinuousClock.now
        channel.send(.key(code: 30, pressed: true), on: stream)
        try await FakeHostPrograms.until { pings(host) >= 2 }
        #expect(ContinuousClock.now - pressed >= .milliseconds(300))
        try await FakeHostPrograms.until { pings(host) >= 4 }
        #expect(ContinuousClock.now - pressed < .seconds(3))
        channel.send(.key(code: 30, pressed: false), on: stream)
        #expect(try await laterPings(host) == 0)
        await close(link)
    }

    @Test func theKeysOfAStreamThatIsOverAreForgotten() async throws {
        let host = try FakeHostPrograms()
        let link = await connect(host, quiet())
        let inbox = Inbox()
        let closedHere = channel.open(Inbox().receive), closedThere = channel.open(inbox.receive)
        channel.send(.key(code: 30, pressed: true), on: closedHere)
        channel.send(.key(code: 31, pressed: true), on: closedThere)
        channel.close(closedHere, reason: "closed")
        try await FakeHostPrograms.until { pings(host) >= 2 }
        channel.send(.title("do:close"), on: closedThere)
        try await FakeHostPrograms.until { inbox.messages.last == .close(reason: "closed") }
        #expect(try await laterPings(host) == 0)
        await close(link)
    }

    @Test func aHostThatReadsNothingNeitherBlocksASenderNorKeepsTheConnection() async throws {
        let host = try FakeHostPrograms()
        var timing = LinkTiming.fast
        timing.mediaSilence = .seconds(1)
        let link = await connect(host, timing)
        let stream = channel.open(Inbox().receive)
        channel.send(.title("do:deaf"), on: stream)
        try await FakeHostPrograms.until { !host.entries("media", "deaf").isEmpty }
        let picture = VideoPicture(
            sequence: 1, capturedAt: 1, width: 1, height: 1, isKeyFrame: true, data: Data(count: 1 << 20))
        let began = ContinuousClock.now
        for _ in 0..<64 { channel.send(.video(picture), on: stream) }
        #expect(ContinuousClock.now - began < .seconds(1))
        // It still sends pings, so only closing ends it.
        await close(link)
        #expect(host.processes("media").allSatisfy { !FakeHostPrograms.isRunning($0) })
    }

    @Test func silenceEndsTheConnection() async throws {
        let host = try FakeHostPrograms(media: "mute")
        var timing = LinkTiming.fast
        timing.mediaSilence = .milliseconds(500)
        let link = await connect(host, timing)
        let end = await link.ended()
        #expect(end.cause == .failed("The host stopped answering."))
        #expect(host.processes("media").allSatisfy { !FakeHostPrograms.isRunning($0) })
    }

    @Test func anotherProtocolIsAHostOutOfDate() async throws {
        let host = try FakeHostPrograms(media: "newer")
        let link = channel.connect(host.commands.media, timing: .fast)
        #expect(await link.greeting() == false)
        #expect(await link.ended().cause == .outdated)
        #expect(channel.generation == 0)
    }
}
