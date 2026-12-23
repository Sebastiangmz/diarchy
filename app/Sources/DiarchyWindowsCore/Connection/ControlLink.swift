import Foundation
import os

extension HostRequestError {
    static let disconnected = HostRequestError(
        code: "disconnected", message: "Not connected to the host. Try again in a moment.")
    static let timedOut = HostRequestError(code: "timeout", message: "The host did not answer in time. Try again.")
    static let incomplete = HostRequestError(
        code: "internal", message: "The host sent an incomplete answer. Update Diarchy on the host.")
}

/// One connection of the control channel: from the start of its program to its end.
@MainActor
final class ControlLink {
    private enum Input: Sendable {
        case line(HostLine)
        case unreadable
        case ended(ChildPipe.Exit)
    }

    private struct Waiting {
        var answer: CheckedContinuation<Result<HostLine, HostRequestError>, Never>
        var limit: Task<Void, Never>
    }

    /// What the last `hello` said.
    var screens: [MacScreen]
    private(set) var greeted = false

    private let timing: LinkTiming
    private let onGreeting: @MainActor (HostLine) -> Void
    private let onEvent: @MainActor (HostLine) -> Void
    private let pipe = ChildPipe()
    private var waiting: [Int: Waiting] = [:]
    private var lastID = 0
    private var greetingID = 0
    /// Why this end gave up; `nil` while it has not.
    private var cause: LinkEnd.Cause?
    private var watch: Task<Void, Never>?
    private var finished: Task<LinkEnd, Never>?

    init(
        _ arguments: [String], screens: [MacScreen], timing: LinkTiming,
        onGreeting: @escaping @MainActor (HostLine) -> Void, onEvent: @escaping @MainActor (HostLine) -> Void
    ) {
        self.screens = screens
        self.timing = timing
        self.onGreeting = onGreeting
        self.onEvent = onEvent

        let (inputs, input) = AsyncStream.makeStream(of: Input.self)
        let lines = OSAllocatedUnfairLock(initialState: LineReader())
        do {
            try pipe.start(
                arguments,
                read: { bytes in
                    guard let complete = lines.withLock({ $0.read(bytes) }) else {
                        input.yield(.unreadable)
                        return
                    }
                    let decoder = JSONDecoder()
                    for line in complete {
                        // Anything that is not one of the host's objects is ignored, as unknown events are.
                        if let decoded = try? decoder.decode(HostLine.self, from: line) { input.yield(.line(decoded)) }
                    }
                },
                ended: { exit in
                    input.yield(.ended(exit))
                    input.finish()
                })
        } catch {
            cause = .failed("Cannot start the connection: \(error.localizedDescription)")
            input.finish()
        }
        greetingID = send(.hello(screens))
        watch = Task { [weak self] in
            try? await Task.sleep(for: timing.connectLimit)
            if !Task.isCancelled { self?.fail(LinkEnd.unanswered) }
        }
        // Not cancelled with the caller: `close` lets the Host answer before the end.
        finished = Task { await self.consume(inputs) }
    }

    /// Returns when the program is gone and every waiting request has failed.
    func ended() async -> LinkEnd {
        await finished!.value
    }

    func ask(_ request: ControlRequest, within limit: Duration) async throws(HostRequestError) -> HostLine {
        guard cause == nil else { throw .disconnected }
        let result: Result<HostLine, HostRequestError> = await withCheckedContinuation { answer in
            let id = send(request)
            let limit = Task { [weak self] in
                try? await Task.sleep(for: limit)
                if !Task.isCancelled { self?.settle(id, .failure(.timedOut)) }
            }
            waiting[id] = Waiting(answer: answer, limit: limit)
        }
        return try result.get()
    }

    /// Closes this end; the Host gives its windows back and ends, which `ended` waits for.
    func close() {
        fail(.closed, grace: greeted ? timing.goodbye : .zero)
    }

    /// Ends an attempt that has not greeted yet, to make room for a new one.
    func abandon() {
        if !greeted { fail(.abandoned) }
    }

    private func fail(_ reason: LinkEnd.Cause, grace: Duration = .zero) {
        guard cause == nil else { return }
        cause = reason
        watch?.cancel()
        for id in Array(waiting.keys) { settle(id, .failure(.disconnected)) }
        pipe.end(after: grace)
    }

    private func consume(_ inputs: AsyncStream<Input>) async -> LinkEnd {
        var exit: ChildPipe.Exit?
        for await input in inputs {
            switch input {
            case .line(let line) where cause == nil: receive(line)
            case .line: break
            case .unreadable: fail(LinkEnd.unreadable)
            case .ended(let ended): exit = ended
            }
        }
        let cause = cause ?? exit.map(LinkEnd.cause) ?? .closed
        fail(cause)
        return LinkEnd(greeted: greeted, cause: cause)
    }

    private func receive(_ line: HostLine) {
        if line.event != nil {
            if greeted { onEvent(line) }
        } else if let id = line.id {
            let refused = line.error.map { HostRequestError(code: $0.code, message: $0.message) } ?? .incomplete
            if id == greetingID {
                greet(line, refused: refused)
            } else {
                settle(id, line.ok == true ? .success(line) : .failure(refused))
            }
        }
    }

    private func greet(_ line: HostLine, refused: HostRequestError) {
        guard !greeted else { return }
        guard line.ok == true else { return fail(.failed(refused.message)) }
        guard line.protocol == ControlRequest.version else { return fail(.outdated) }
        greeted = true
        onGreeting(line)
        watch?.cancel()
        watch = Task { [weak self, pipe, timing] in
            let silent = await pipe.awaitSilence(every: timing.controlPing, limit: timing.controlSilence) {
                _ = self?.send(ControlRequest(do: "ping"))
            }
            if silent { self?.fail(LinkEnd.silent) }
        }
    }

    private func send(_ request: ControlRequest) -> Int {
        lastID += 1
        var request = request
        request.id = lastID
        // Only strings and integers, which always encode.
        var line = try! JSONEncoder().encode(request)
        line.append(0x0A)
        pipe.write(line)
        return lastID
    }

    private func settle(_ id: Int, _ result: Result<HostLine, HostRequestError>) {
        guard let request = waiting.removeValue(forKey: id) else { return }
        request.limit.cancel()
        request.answer.resume(returning: result)
    }
}
