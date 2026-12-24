import Foundation
import os

/// The files channel over a child process, sections 5 and 9. It connects again by itself.
@MainActor
public final class LiveFileChannel: FileChannel {
    public private(set) var state = FileChannelState.stopped {
        didSet { if state != oldValue { onState?(state) } }
    }
    public var onState: ((FileChannelState) -> Void)?
    public var onMessage: ((FileMessage, UInt32) -> Void)?
    public nonisolated let sender: @Sendable (FileMessage, UInt32) -> Void

    private let arguments: [String]
    private let timing: LinkTiming
    /// The connection that greeted and still lives: senders on any thread find it here.
    private let live: OSAllocatedUnfairLock<FileLink?>
    private var loop: Task<Void, Never>?
    private var stream: UInt32 = 1

    /// `arguments` are the program's path and its arguments: `diarchy-ssh --own -- diarchy-files channel`.
    public convenience init(arguments: [String]) {
        self.init(arguments: arguments, timing: LinkTiming())
    }

    init(arguments: [String], timing: LinkTiming) {
        self.arguments = arguments
        self.timing = timing
        let live = OSAllocatedUnfairLock<FileLink?>(initialState: nil)
        self.live = live
        sender = { message, stream in live.withLock { $0 }?.write(message, on: stream) }
    }

    public func newStream() -> UInt32 {
        defer { stream += 2 }
        return stream
    }

    public func send(_ message: FileMessage, on stream: UInt32) { sender(message, stream) }

    public func start() {
        guard loop == nil else { return }
        state = .connecting
        loop = Task { await stayConnected() }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
        live.withLock { $0 = nil }
        state = .stopped
    }

    private func stayConnected() async {
        var backoff = Backoff(first: timing.firstRetry, last: timing.lastRetry)
        while !Task.isCancelled {
            let began = ContinuousClock.now
            let link = FileLink(timing)
            let end = await link.run(
                arguments,
                greeted: {
                    self.live.withLock { $0 = link }
                    self.state = .ready
                },
                received: { self.onMessage?($0, $1) })
            // `stop` has said everything.
            guard !Task.isCancelled else { return }
            live.withLock { $0 = nil }
            if ContinuousClock.now - began >= timing.stable { backoff.reset() }
            // A connection that worked is tried again before anything is wrong.
            if end.greeted && end.cause != .outdated {
                state = .connecting
            } else if let reason = end.message {
                state = .unavailable(reason)
            }
            try? await Task.sleep(for: end.cause == .outdated ? timing.updateRetry : backoff.next())
        }
    }
}

/// What waits to be written. `D` and `F` wait behind everything else, in their own order: a message that the hand waits
/// for is not stuck behind data, and an `F` never overtakes its data.
private struct Outbox: Sendable {
    private var messages = ArraySlice<Data>()
    private var files = ArraySlice<(stream: UInt32, bytes: Data)>()
    /// Somebody is taking them out.
    var writing = false

    mutating func add(_ bytes: Data, of message: FileMessage, on stream: UInt32) {
        switch message {
        case .data, .fileEnd:
            files.append((stream, bytes))
        case .stop:
            // The transfer is over: what waits of it is not worth the line.
            files.removeAll { $0.stream == stream }
            messages.append(bytes)
        default:
            messages.append(bytes)
        }
    }

    mutating func next() -> Data? {
        if let bytes = messages.popFirst() { return bytes }
        if let file = files.popFirst() { return file.bytes }
        writing = false
        return nil
    }
}

/// One connection of the files channel: from the start of its program to its end. Writing is for any thread.
@MainActor
private final class FileLink {
    private enum Input: Sendable {
        case greeting(UInt16)
        case message(FileMessage, UInt32)
        /// A list of this stream holds a name that is none.
        case refused(UInt32)
        case unreadable
        case ended(ChildPipe.Exit)
    }

    private let timing: LinkTiming
    private nonisolated let pipe = ChildPipe()
    private nonisolated let outbox = OSAllocatedUnfairLock(initialState: Outbox())
    private var isGreeted = false
    /// Why this end gave up; nil while it has not.
    private var cause: LinkEnd.Cause?
    private var watch: Task<Void, Never>?

    init(_ timing: LinkTiming) {
        self.timing = timing
    }

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
    }

    nonisolated func write(_ message: FileMessage, on stream: UInt32) {
        let bytes = message.frame(stream: stream).encoded()
        let idle = outbox.withLock { outbox in
            outbox.add(bytes, of: message, on: stream)
            defer { outbox.writing = true }
            return !outbox.writing
        }
        // One message at a time leaves the queue, so that a later one can still go before it.
        if idle { pipe.write { self.outbox.withLock { $0.next() } } }
    }

    /// Returns when the program is gone, or at once when the task is cancelled, which ends the program.
    func run(
        _ arguments: [String], greeted: () -> Void, received: (FileMessage, UInt32) -> Void
    ) async -> LinkEnd {
        let (inputs, input) = AsyncStream.makeStream(of: Input.self)
        let reader = OSAllocatedUnfairLock(initialState: WireReader())
        do {
            try pipe.start(
                arguments, read: { self.read($0, with: reader, into: input) },
                ended: { exit in
                    input.yield(.ended(exit))
                    input.finish()
                })
        } catch {
            return LinkEnd(greeted: false, cause: .failed("Cannot start the connection: \(error.localizedDescription)"))
        }
        write(.hello(protocol: FileMessage.protocolVersion, version: Self.version), on: 0)
        watch = Task { [weak self, timing] in
            try? await Task.sleep(for: timing.connectLimit)
            if !Task.isCancelled { self?.fail(LinkEnd.unanswered) }
        }
        var exit: ChildPipe.Exit?
        for await next in inputs {
            if Task.isCancelled { break }
            switch next {
            case .ended(let ended): exit = ended
            case _ where cause != nil: break
            case .greeting(let number) where !isGreeted:
                guard number == FileMessage.protocolVersion else {
                    fail(.outdated)
                    break
                }
                isGreeted = true
                keepAlive()
                greeted()
            case .message(let message, let stream) where isGreeted: received(message, stream)
            case .refused(let stream) where isGreeted:
                let refusal = FileMessage.stop(reason: "The host sent a file name that is not allowed.")
                write(refusal, on: stream)
                received(refusal, stream)
            case .unreadable: fail(LinkEnd.unreadable)
            case .greeting, .message, .refused: break
            }
        }
        watch?.cancel()
        if Task.isCancelled { pipe.end(after: .seconds(1)) }
        return LinkEnd(greeted: isGreeted, cause: cause ?? exit.map(Self.cause) ?? .closed)
    }

    private static func cause(of exit: ChildPipe.Exit) -> LinkEnd.Cause {
        // `diarchy-files channel` without its service.
        exit.status == 69
            ? .failed("The file service is not running on the host. Install on the host again.")
            : LinkEnd.cause(of: exit)
    }

    private func keepAlive() {
        watch?.cancel()
        watch = Task { [weak self, pipe, timing] in
            let silent = await pipe.awaitSilence(every: timing.controlPing, limit: timing.controlSilence) {
                self?.write(.ping(token: 0), on: 0)
            }
            if silent { self?.fail(LinkEnd.silent) }
        }
    }

    private func fail(_ reason: LinkEnd.Cause) {
        guard cause == nil else { return }
        cause = reason
        watch?.cancel()
        pipe.end(after: .zero)
    }

    /// Runs on the pipe's reading thread. Pings are answered here, whatever the main thread does.
    private nonisolated func read(
        _ bytes: Data, with reader: OSAllocatedUnfairLock<WireReader>, into input: AsyncStream<Input>.Continuation
    ) {
        do {
            for frame in try reader.withLock({ try $0.read(bytes) }) {
                let message: FileMessage
                do {
                    guard let known = try FileMessage(frame) else { continue }
                    message = known
                } catch {
                    // A list with a name that is none ends its transfer, not the connection.
                    let list = frame.type == UInt8(ascii: "O") || frame.type == UInt8(ascii: "E")
                    guard list, frame.stream != 0 else { throw error }
                    input.yield(.refused(frame.stream))
                    continue
                }
                switch message {
                case .hello(let number, _) where frame.stream == 0: input.yield(.greeting(number))
                case .ping(let token) where frame.stream == 0: write(.pong(token: token), on: 0)
                case .hello, .ping, .pong: break
                default:
                    if frame.stream != 0 { input.yield(.message(message, frame.stream)) }
                }
            }
        } catch {
            input.yield(.unreadable)
        }
    }
}
