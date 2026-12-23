import Foundation
import os

/// The media channel over a child process. Its connections come and go; `LiveHostSession` starts them.
public final class LiveMediaChannel: MediaChannel {
    /// The receiver of one stream. The lock is held while it runs, so that nothing reaches it after `mute` returns.
    /// Recursive, because a receiver may close its own stream.
    private final class Receiver: Sendable {
        private let lock = NSRecursiveLock()
        private let muted = OSAllocatedUnfairLock(initialState: false)
        // Never moved through a generic lock: reading a closure out of one wraps it once more each time, and after
        // some thousand pictures releasing it overflows the stack.
        private let receive: @Sendable (MediaMessage) -> Void

        init(_ receive: @escaping @Sendable (MediaMessage) -> Void) {
            self.receive = receive
        }

        func deliver(_ message: MediaMessage) {
            lock.withLock {
                if !muted.withLock({ $0 }) { receive(message) }
            }
        }

        func mute() {
            lock.withLock { muted.withLock { $0 = true } }
        }
    }

    private struct State {
        /// The connection that greeted and still lives.
        var link: MediaLink?
        var generation = 0
        var lastStream: UInt32 = 0
        /// Streams that are open. A stream that is over stays until its `.close` was delivered, so `close` can mute it.
        var streams: [UInt32: (receiver: Receiver, over: Bool)] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let delivery = DispatchQueue(label: "dev.sebastiangmz.diarchy.windows.media")

    init() {}

    public var generation: Int { state.withLock { $0.generation } }
    public var silence: Duration { state.withLock { $0.link }?.silence ?? .zero }

    public func open(_ receive: @escaping @Sendable (MediaMessage) -> Void) -> UInt32 {
        let receiver = Receiver(receive)
        return state.withLock { state in
            state.lastStream += 1
            let number = state.lastStream
            state.streams[number] = (receiver, false)
            if state.link == nil { finish(number, "disconnected", &state) }
            return number
        }
    }

    public func send(_ message: MediaMessage, on stream: UInt32) {
        let bytes = message.frame(stream: stream).encoded()
        state.withLock { state in
            guard state.streams[stream]?.over == false, let link = state.link else { return }
            link.write(bytes)
            if case .key(let code, let pressed) = message { link.key(code, down: pressed, on: stream) }
        }
    }

    public func close(_ stream: UInt32, reason: String) {
        let bytes = MediaMessage.close(reason: reason).frame(stream: stream).encoded()
        let closed: Receiver? = state.withLock { state in
            guard let entry = state.streams.removeValue(forKey: stream) else { return nil }
            if !entry.over {
                state.link?.write(bytes)
                state.link?.releaseKeys(of: stream)
            }
            return entry.receiver
        }
        // Outside the lock of the state: this waits for a receiver that is running.
        closed?.mute()
    }

    /// Starts one connection. It counts as up once the Host greeted.
    func connect(_ arguments: [String], timing: LinkTiming) -> MediaLink {
        MediaLink(self, arguments, timing: timing)
    }

    static func wallClock() -> UInt64 { clock_gettime_nsec_np(CLOCK_REALTIME) / 1000 }

    fileprivate func up(_ link: MediaLink) {
        state.withLock {
            $0.link = link
            $0.generation += 1
        }
    }

    fileprivate func down(_ link: MediaLink) {
        state.withLock { state in
            guard state.link === link else { return }
            state.link = nil
            for (number, entry) in state.streams where !entry.over { finish(number, "disconnected", &state) }
        }
    }

    /// A message of a stream from the connection `link`. Queued under the lock, which keeps the order of arrival.
    fileprivate func deliver(_ message: MediaMessage, on number: UInt32, from link: MediaLink) {
        state.withLock { state in
            guard state.link === link, let entry = state.streams[number], !entry.over else { return }
            if case .close(let reason) = message {
                finish(number, reason, &state)
            } else {
                delivery.async { entry.receiver.deliver(message) }
            }
        }
    }

    private func finish(_ number: UInt32, _ reason: String, _ state: inout State) {
        guard let receiver = state.streams[number]?.receiver else { return }
        state.streams[number] = (receiver, true)
        state.link?.releaseKeys(of: number)
        delivery.async { [self] in
            receiver.deliver(.close(reason: reason))
            self.state.withLock { $0.streams[number] = nil }
        }
    }
}

/// One connection of the media channel: from the start of its program to its end.
final class MediaLink: Sendable {
    private struct HeldKey: Hashable {
        var stream: UInt32
        var code: UInt16
    }

    private struct State {
        var reader = WireReader()
        var greeted = false
        var cause: LinkEnd.Cause?
        var watch: Task<Void, Never>?
        /// The keys that are down in the Host's windows.
        var held: Set<HeldKey> = []
        var keyPings: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let pipe = ChildPipe()
    private let channel: LiveMediaChannel
    private let timing: LinkTiming
    private let greetings: AsyncStream<Void>
    private let greetingSignal: AsyncStream<Void>.Continuation
    /// Finishes when the program is gone.
    private let gone: AsyncStream<Void>

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
    }

    fileprivate init(_ channel: LiveMediaChannel, _ arguments: [String], timing: LinkTiming) {
        self.channel = channel
        self.timing = timing
        (greetings, greetingSignal) = AsyncStream.makeStream()
        let (gone, exited) = AsyncStream.makeStream(of: Void.self)
        self.gone = gone
        // Stored before the program starts: its greeting or its end cancels it.
        let limit = Task {
            try? await Task.sleep(for: timing.connectLimit)
            if !Task.isCancelled { fail(LinkEnd.unanswered) }
        }
        state.withLock { $0.watch = limit }
        do {
            try pipe.start(
                arguments, read: { self.read($0) },
                ended: { exit in
                    self.fail(LinkEnd.cause(of: exit))
                    exited.finish()
                })
        } catch {
            fail(.failed("Cannot start the connection: \(error.localizedDescription)"))
            exited.finish()
            return
        }
        write(.hello(protocol: MediaMessage.protocolVersion, version: Self.version))
    }

    /// True when the Host greets; false when the connection ends before that.
    func greeting() async -> Bool {
        for await _ in greetings { return true }
        return false
    }

    /// Returns when the program is gone and every stream was told. Call it once.
    func ended() async -> LinkEnd {
        // Not cancelled with the caller, who closes the connection first and then waits for this.
        await Task { for await _ in gone {} }.value
        return state.withLock { LinkEnd(greeted: $0.greeted, cause: $0.cause ?? .closed) }
    }

    func close() {
        fail(.closed, grace: .seconds(1))
    }

    /// Ends an attempt that has not greeted yet, to make room for a new one.
    func abandon() {
        if !state.withLock({ $0.greeted }) { fail(.abandoned) }
    }

    fileprivate var silence: Duration { .now - pipe.lastHeard }

    fileprivate func write(_ bytes: Data) { pipe.write(bytes) }

    fileprivate func key(_ code: UInt16, down: Bool, on stream: UInt32) {
        state.withLock { state in
            let key = HeldKey(stream: stream, code: code)
            if down { state.held.insert(key) } else { state.held.remove(key) }
            paceKeyPings(&state)
        }
    }

    fileprivate func releaseKeys(of stream: UInt32) {
        state.withLock { state in
            state.held = state.held.filter { $0.stream != stream }
            paceKeyPings(&state)
        }
    }

    /// A key that is down repeats on the Host, which lets it go after a second without a word from the Mac, so that a
    /// stalled network does not leave it repeating. So while there is one, the Mac speaks more often.
    private func paceKeyPings(_ state: inout State) {
        if state.held.isEmpty || state.cause != nil {
            state.keyPings?.cancel()
            state.keyPings = nil
        } else if state.keyPings == nil {
            state.keyPings = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: timing.keyPing)
                    // Under the lock, so that none leaves after the last key came up.
                    self.state.withLock { _ in
                        if !Task.isCancelled { write(.ping(token: LiveMediaChannel.wallClock())) }
                    }
                }
            }
        }
    }

    private func write(_ message: MediaMessage) { write(message.frame(stream: 0).encoded()) }

    private func fail(_ reason: LinkEnd.Cause, grace: Duration = .zero) {
        let first: Bool = state.withLock { state in
            guard state.cause == nil else { return false }
            state.cause = reason
            state.watch?.cancel()
            state.watch = nil
            paceKeyPings(&state)
            return true
        }
        guard first else { return }
        channel.down(self)
        pipe.end(after: grace)
        greetingSignal.finish()
    }

    /// Runs on the pipe's reading thread.
    private func read(_ bytes: Data) {
        do {
            let frames = try state.withLock { try $0.reader.read(bytes) }
            for frame in frames {
                if let message = try MediaMessage(frame) { receive(message, on: frame.stream) }
            }
        } catch {
            fail(LinkEnd.unreadable)
        }
    }

    private func receive(_ message: MediaMessage, on stream: UInt32) {
        guard stream == 0 else { return channel.deliver(message, on: stream, from: self) }
        switch message {
        case .hello(let version, _):
            if version == MediaMessage.protocolVersion { greeted() } else { fail(.outdated) }
        case .ping(let token): write(.pong(token: token, microseconds: LiveMediaChannel.wallClock()))
        default: break
        }
    }

    private func greeted() {
        let first: Bool = state.withLock { state in
            guard !state.greeted, state.cause == nil else { return false }
            state.greeted = true
            state.watch?.cancel()
            state.watch = Task { [pipe, timing] in
                let silent = await pipe.awaitSilence(every: timing.mediaPing, limit: timing.mediaSilence) {
                    self.write(.ping(token: LiveMediaChannel.wallClock()))
                }
                if silent { self.fail(LinkEnd.silent) }
            }
            return true
        }
        guard first else { return }
        channel.up(self)
        greetingSignal.yield()
        greetingSignal.finish()
    }
}
