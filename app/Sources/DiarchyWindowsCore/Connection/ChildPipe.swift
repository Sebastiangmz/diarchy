import Foundation
import os

/// A program on this Mac with pipes to its standard streams, in a process group of its own. Writing never blocks the
/// caller; what the program writes arrives on a thread of its own. When this process dies, the pipes close and the
/// program ends.
final class ChildPipe: Sendable {
    struct Exit: Equatable, Sendable {
        /// `128 + signal` when a signal ended it.
        var status: Int32
        /// The last line it wrote to stderr.
        var lastErrorLine: String?
    }

    private struct State {
        var input: Int32 = -1
        var process: Process?
        var lastHeard = ContinuousClock.now
        /// The end of what it wrote to stderr.
        var errors = Data()
        var status: Int32 = 255
        var over = false
    }

    /// How long output may still arrive after the program ended; something it left behind can hold the pipes.
    private static let drain: DispatchTimeInterval = .seconds(1)
    private static let errorLineLimit = 200
    private static let errorTailSize = 4096

    // `Process` is not Sendable: it is only reached under this lock.
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let writing = DispatchQueue(label: "dev.sebastiangmz.diarchy.windows.write")

    deinit {
        let input = state.withLockUnchecked { $0.input }
        if input >= 0 { close(input) }
    }

    var lastHeard: ContinuousClock.Instant { state.withLockUnchecked { $0.lastHeard } }

    /// `arguments` are the program's path and its arguments. `read` gets the bytes of its standard output; `ended` is
    /// called once, after the last of them. Call it once.
    func start(
        _ arguments: [String], read: @escaping @Sendable (Data) -> Void, ended: @escaping @Sendable (Exit) -> Void
    ) throws {
        let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        let parts = DispatchGroup()
        for _ in 0..<3 { parts.enter() }
        process.terminationHandler = { [self] process in
            let signalled = process.terminationReason == .uncaughtSignal
            let status = process.terminationStatus + (signalled ? 128 : 0)
            state.withLockUnchecked { $0.status = status }
            parts.leave()
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.drain) { [self] in
                signal(SIGKILL)
                finish(ended)
            }
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            for _ in 0..<3 { parts.leave() }
            throw error
        }

        // A descriptor of this object's own: `process` keeps the pipe, and its end would hold the input open.
        let standardInput = fcntl(input.fileHandleForWriting.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        try? input.fileHandleForWriting.close()
        // A program that stopped reading must not kill this process with SIGPIPE.
        _ = fcntl(standardInput, F_SETNOSIGPIPE, 1)
        state.withLockUnchecked {
            $0.input = standardInput
            $0.process = process
            $0.lastHeard = .now
        }
        Self.drain(output.fileHandleForReading.fileDescriptor, leaving: parts) { [self] bytes in
            state.withLockUnchecked { $0.lastHeard = .now }
            read(bytes)
        }
        Self.drain(errors.fileHandleForReading.fileDescriptor, leaving: parts) { [self] bytes in
            state.withLockUnchecked { $0.errors = Data(($0.errors + bytes).suffix(Self.errorTailSize)) }
        }
        parts.notify(queue: .global()) { [self] in finish(ended) }
    }

    /// Queues `data`; a program that does not read makes the queue wait, never the caller.
    func write(_ data: Data) {
        writing.async { [self] in put(data) }
    }

    /// Writes what `next` hands out until it returns nil, for a caller that orders what waits by itself. It is asked
    /// for the next piece only when the one before is written.
    func write(next: @escaping @Sendable () -> Data?) {
        writing.async { [self] in
            while let data = next() { put(data) }
        }
    }

    private func put(_ data: Data) {
        let input = state.withLockUnchecked { $0.input }
        guard input >= 0 else { return }
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(input, buffer.baseAddress! + offset, buffer.count - offset)
                if written > 0 {
                    offset += written
                } else if errno != EINTR {
                    return  // The program is gone; `ended` reports it.
                }
            }
        }
    }

    /// Ends the program: its input closes. What still runs after `grace` gets SIGTERM, and a second later SIGKILL.
    func end(after grace: Duration) {
        writing.async { [self] in
            let input = state.withLockUnchecked { state in
                defer { state.input = -1 }
                return state.input
            }
            if input >= 0 { close(input) }
        }
        if grace == .zero { signal(SIGTERM) }
        Task { [self] in
            if grace > .zero {
                try? await Task.sleep(for: grace)
                signal(SIGTERM)
            }
            try? await Task.sleep(for: .seconds(1))
            signal(SIGKILL)
        }
    }

    /// Calls `ping` every `every`. Returns true once nothing arrived for `limit`, false when the task is cancelled.
    func awaitSilence(
        every: Duration, limit: Duration, isolation: isolated (any Actor)? = #isolation, ping: () -> Void
    ) async -> Bool {
        var nextPing = ContinuousClock.now
        while !Task.isCancelled {
            let now = ContinuousClock.now
            if now >= lastHeard + limit { return true }
            if now >= nextPing {
                ping()
                nextPing = now + every
            }
            try? await Task.sleep(until: min(nextPing, lastHeard + limit), clock: .continuous)
        }
        return false
    }

    /// A signal to the whole process group, unless the program and its pipes are done: the number may be reused then.
    private func signal(_ number: Int32) {
        state.withLockUnchecked { state in
            guard !state.over, let process = state.process else { return }
            _ = killpg(process.processIdentifier, number)
        }
    }

    private func finish(_ ended: @Sendable (Exit) -> Void) {
        let exit: Exit? = state.withLockUnchecked { state in
            guard !state.over else { return nil }
            state.over = true
            // The process holds its termination handler, which holds this object.
            state.process = nil
            return Exit(status: state.status, lastErrorLine: Self.lastLine(state.errors))
        }
        if let exit { ended(exit) }
    }

    private static func lastLine(_ output: Data) -> String? {
        // ssh frames its warnings with `@`.
        let framing = CharacterSet(charactersIn: "@").union(.whitespaces)
        return String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: framing) }.last { !$0.isEmpty }
            .map { String($0.prefix(errorLineLimit)) }
    }

    /// Reads a copy of `descriptor` to its end on a thread of its own.
    private static func drain(
        _ descriptor: Int32, leaving parts: DispatchGroup, read: @escaping @Sendable (Data) -> Void
    ) {
        let own = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let count = Darwin.read(own, &buffer, buffer.count)
                if count > 0 {
                    read(Data(buffer[0..<count]))
                } else if count == 0 || errno != EINTR {
                    break
                }
            }
            close(own)
            parts.leave()
        }
    }
}
