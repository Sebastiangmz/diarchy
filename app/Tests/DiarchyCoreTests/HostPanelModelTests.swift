import Foundation
import Testing
@testable import DiarchyCore

/// Events a test waits for, so nothing sleeps.
private actor Mailbox<Element: Sendable> {
    private var items: [Element] = []
    private var waiter: CheckedContinuation<Element, Never>?

    func send(_ item: Element) {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: item)
        } else {
            items.append(item)
        }
    }

    func next() async -> Element {
        if !items.isEmpty { return items.removeFirst() }
        return await withCheckedContinuation { waiter = $0 }
    }
}

/// The host and the clock as the test drives them: every metrics call waits for `answer`, every pause for `elapse`.
@MainActor
private final class FakeHost {
    private(set) var now = ContinuousClock.now
    private(set) var calls = 0
    let started = Mailbox<Void>()
    let pauses = Mailbox<Duration>()
    private var pending: CheckedContinuation<HostMetrics, any Error>?
    private var wake: AsyncStream<Void>.Continuation?

    lazy var model = HostPanelModel(
        fetch: { [unowned self] in try await fetch() }, now: { [unowned self] in now },
        sleep: { [unowned self] in try await sleep($0) })

    func answer(uptime: Double) { resume(with: .success(Self.metrics(uptime))) }
    func fail(_ error: HostAgentError) { resume(with: .failure(error)) }

    func advance(by duration: Duration) { now += duration }

    func elapse(_ duration: Duration) {
        advance(by: duration)
        wake?.yield()
    }

    static func metrics(_ uptime: Double) -> HostMetrics {
        var metrics = HostMetrics()
        metrics.uptimeS = uptime
        return metrics
    }

    private func resume(with result: Result<HostMetrics, HostAgentError>) {
        let continuation = pending
        pending = nil
        continuation?.resume(with: result.mapError { $0 })
    }

    private func fetch() async throws -> HostMetrics {
        calls += 1
        return try await withCheckedThrowingContinuation {
            pending = $0
            Task { await started.send(()) }
        }
    }

    private func sleep(_ duration: Duration) async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        wake = continuation
        await pauses.send(duration)
        for await _ in stream { break }
        try Task.checkCancellation()
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct HostPanelModelTests {
    private static let unreachable = HostAgentError.transport("diarchy-route: Host is unreachable on LAN and Tailscale")
    private static let unreachableReason =
        "Host is unreachable on LAN and Tailscale. Check that the host is on and connected."

    @Test func asksEveryThreeSecondsWhileVisible() async {
        let host = FakeHost()
        #expect(host.model.state == .loading)
        #expect(host.calls == 0)
        host.model.setVisible(true)
        await host.started.next()
        host.answer(uptime: 1)
        #expect(await host.pauses.next() == .seconds(3))
        #expect(host.model.state == .data(FakeHost.metrics(1)))

        host.elapse(.seconds(3))
        await host.started.next()
        host.answer(uptime: 2)
        _ = await host.pauses.next()
        #expect(host.model.state == .data(FakeHost.metrics(2)))
        host.model.setVisible(false)
    }

    @Test func aClosedMenuAsksNothing() async {
        let host = FakeHost()
        host.model.setVisible(true)
        await host.started.next()
        host.answer(uptime: 1)
        _ = await host.pauses.next()

        await host.model.setVisible(false)?.value
        #expect(host.calls == 1)
    }

    @Test func reopeningDuringACallDoesNotStartASecondOne() async {
        let host = FakeHost()
        host.model.setVisible(true)
        await host.started.next()
        host.model.setVisible(false)
        host.model.setVisible(true)
        host.answer(uptime: 1)
        _ = await host.pauses.next()
        #expect(host.calls == 1)
        #expect(host.model.state == .data(FakeHost.metrics(1)))
        await host.model.setVisible(false)?.value
    }

    @Test func aHostThatIsAwayFromTheStartIsOfflineWithAReason() async {
        let host = FakeHost()
        host.model.setVisible(true)
        await host.started.next()
        host.fail(Self.unreachable)
        _ = await host.pauses.next()
        #expect(host.model.state == .offline(reason: Self.unreachableReason))

        host.elapse(.seconds(3))
        await host.started.next()
        host.answer(uptime: 7)
        _ = await host.pauses.next()
        #expect(host.model.state == .data(FakeHost.metrics(7)))
        host.model.setVisible(false)
    }

    @Test func aLostHostKeepsTheLastDataWithItsAge() async {
        let host = FakeHost()
        host.model.setVisible(true)
        await host.started.next()
        host.answer(uptime: 1)
        _ = await host.pauses.next()

        for age in [3, 6] {
            host.elapse(.seconds(3))
            await host.started.next()
            host.fail(Self.unreachable)
            _ = await host.pauses.next()
            #expect(
                host.model.state
                    == .stale(FakeHost.metrics(1), age: .seconds(age), reason: Self.unreachableReason))
            #expect(host.model.state.note == "\(age) s old")
        }
        host.model.setVisible(false)
    }

    @Test func oldDataIsMarkedAsOldTheMomentTheMenuReopens() async {
        let host = FakeHost()
        host.model.setVisible(true)
        await host.started.next()
        host.answer(uptime: 1)
        _ = await host.pauses.next()
        await host.model.setVisible(false)?.value

        host.advance(by: .seconds(300))
        host.model.setVisible(true)
        #expect(host.model.state == .stale(FakeHost.metrics(1), age: .seconds(300), reason: nil))
        #expect(host.model.state.note == "5 min old")

        await host.started.next()
        host.answer(uptime: 2)
        _ = await host.pauses.next()
        #expect(host.model.state == .data(FakeHost.metrics(2)))
        host.model.setVisible(false)
    }

    @Test(arguments: [
        (
            HostAgentError.transport("diarchy-ssh: host key not confirmed. Open Diarchy and confirm the host key."),
            "Host key not confirmed. Open Diarchy and confirm the host key."
        ),
        (
            HostAgentError.timedOut(command: "diarchy-host metrics"),
            "The host did not answer in time. Check that the host is on and connected."
        ),
        (
            HostAgentError.agent(code: .usage, message: "unknown command: metrics"),
            "The host agent is older than this app. Open Settings and choose Install on the Host."
        ),
        (
            HostAgentError.malformedOutput("diarchy-host metrics returned nothing (No such file or directory)"),
            "diarchy-host metrics returned nothing (No such file or directory). Open Settings and choose Install on the Host."
        ),
    ])
    func offlineReasonsSayWhatToDo(error: HostAgentError, reason: String) async {
        let host = FakeHost()
        host.model.setVisible(true)
        await host.started.next()
        host.fail(error)
        _ = await host.pauses.next()
        #expect(host.model.state == .offline(reason: reason))
        host.model.setVisible(false)
    }
}
