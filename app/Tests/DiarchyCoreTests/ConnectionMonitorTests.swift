import Foundation
import Testing

@testable import DiarchyCore

private func ok(_ stdout: String = "", stderr: String = "", exit: Int32 = 0) -> Result<CommandResult, CommandError> {
    .success(CommandResult(exitCode: exit, stdout: stdout, stderr: stderr))
}

/// Every recovery reported so far, in order.
private final class Reported: @unchecked Sendable {  // `lock` guards `items`
    private let lock = NSLock()
    private var items: [ConnectionRecovery] = []
    var all: [ConnectionRecovery] { lock.withLock { items } }
    func append(_ recovery: ConnectionRecovery) { lock.withLock { items.append(recovery) } }
}

/// A monotonic clock the test advances by hand.
private final class ManualClock: @unchecked Sendable {  // `lock` guards `current`
    private let lock = NSLock()
    private var current = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { current } }
    func advance(by duration: Duration) { lock.withLock { current = current.advanced(by: duration) } }
}

private struct Rig {
    let runner = GatedRunner()
    let sleeper = ManualSleeper()
    let clock = ManualClock()
    let reported = Reported()
    let recoveries: AsyncStream<ConnectionRecovery>
    let connection = ConnectionGate()
    let monitor: ConnectionMonitor

    init(
        learn: Result<CommandResult, CommandError> = ok("changed=0\n"),
        configure: Result<CommandResult, CommandError> = ok(),
        installed: @escaping @Sendable (String) -> Bool = { _ in true }
    ) {
        runner.fake.when("diarchy-ssh", ["--reset"], return: ok())
        runner.fake.when("diarchy-link", ["reconnect"], return: ok())
        runner.fake.when("diarchy-lan-learn", [], return: learn)
        runner.fake.when("diarchy-kvm-configure", [], return: configure)
        let (recoveries, continuation) = AsyncStream.makeStream(of: ConnectionRecovery.self)
        self.recoveries = recoveries
        let sleeper = sleeper
        let clock = clock
        let reported = reported
        monitor = ConnectionMonitor(
            paths: Paths(home: URL(fileURLWithPath: "/tmp/diarchy-home"), payload: nil), runner: runner,
            isExecutable: installed, sleep: { await sleeper.sleep($0) }, now: { clock.now },
            onRecovery: {
                reported.append($0)
                continuation.yield($0)
            }, connection: connection)
    }

    /// Ends the next debounce sleep and returns how long it was.
    @discardableResult
    func endNap() async -> Duration? {
        guard let (duration, wake) = await sleeper.nextNap() else { return nil }
        wake.fire()
        return duration
    }

    /// One learning on its own, to its end.
    func learn() async {
        await monitor.refreshAddresses()
        await monitor.settled()
    }

    func nextRecovery() async -> ConnectionRecovery? {
        for await recovery in recoveries { return recovery }
        return nil
    }
}

private let repair = ["diarchy-link reconnect", "diarchy-ssh --reset", "diarchy-lan-learn"]
/// What moves the shared connection and the link to new addresses.
private let relink = ["diarchy-ssh --reset", "diarchy-link reconnect"]

@Suite(.timeLimit(.minutes(1))) struct ConnectionMonitorTests {
    @Test func aWakeResetsTheConnectionReconnectsTheLinkAndLearnsAddresses() async {
        let rig = Rig()
        await rig.monitor.didWake()
        #expect(await rig.endNap() == .seconds(2))
        #expect(await rig.nextRecovery() == ConnectionRecovery(addressesChanged: false))
        #expect(rig.runner.labels == repair)
    }

    @Test func newAddressesRenderTheLanMouseConfigurationAndMoveTheLinkToThem() async {
        let rig = Rig(learn: ok("changed=1\n"))
        await rig.monitor.didWake()
        await rig.endNap()
        #expect(await rig.nextRecovery() == ConnectionRecovery(addressesChanged: true))
        await rig.monitor.settled()
        #expect(rig.runner.labels == repair + ["diarchy-kvm-configure"] + relink)
    }

    @Test func aHostThatIsAwayIsNotAnError() async {
        let rig = Rig(learn: ok(stderr: "diarchy-ssh: Host is unreachable on LAN and Tailscale\n", exit: 1))
        await rig.monitor.didWake()
        await rig.endNap()
        #expect(await rig.nextRecovery() == ConnectionRecovery(addressesChanged: false))
        #expect(rig.runner.labels == repair)
    }

    @Test func aConfigurationThatCannotBeRenderedIsReported() async {
        let rig = Rig(learn: ok("changed=1\n"), configure: ok(stderr: "diarchy-kvm-configure: boom\n", exit: 1))
        await rig.monitor.didWake()
        await rig.endNap()
        #expect(
            await rig.nextRecovery()
                == ConnectionRecovery(addressesChanged: false, error: "diarchy-kvm-configure: boom"))
    }

    @Test func scriptsThatAreNotInstalledAreSkipped() async {
        let rig = Rig(installed: { $0.hasSuffix("/diarchy-ssh") })
        await rig.monitor.didWake()
        await rig.endNap()
        _ = await rig.nextRecovery()
        #expect(rig.runner.labels == ["diarchy-ssh --reset"])
    }

    @Test func aBurstOfEventsRepairsOnceAfterTwoQuietSeconds() async {
        let rig = Rig()
        await rig.monitor.didWake()
        for await (_, wake) in rig.sleeper.naps {
            await rig.monitor.networkPathChanged("satisfied en0")
            await rig.monitor.networkPathChanged("satisfied en0 gateway")
            wake.fire()
            break
        }
        #expect(await rig.endNap() == .seconds(2))  // the burst restarted the quiet period
        _ = await rig.nextRecovery()
        await rig.monitor.settled()
        #expect(rig.runner.labels == repair)
    }

    @Test func eventsDuringARepairRunItOnceMore() async {
        let rig = Rig()
        let gate = rig.runner.gate("diarchy-ssh --reset")
        await rig.monitor.didWake()
        await rig.endNap()
        await gate.arrived.wait()
        await rig.monitor.didWake()
        await rig.monitor.didWake()
        gate.released.fire()
        _ = await rig.nextRecovery()
        await rig.endNap()
        _ = await rig.nextRecovery()
        await rig.monitor.settled()
        #expect(rig.runner.labels == repair + repair)
    }

    @Test func onlyAChangedNetworkPathCounts() async {
        let rig = Rig()
        await rig.monitor.networkPathChanged("satisfied en0")  // the path at launch
        await rig.monitor.networkPathChanged("satisfied en0")
        await rig.monitor.settled()
        #expect(rig.runner.labels.isEmpty)
        await rig.monitor.networkPathChanged("unsatisfied")
        await rig.endNap()
        _ = await rig.nextRecovery()
        #expect(rig.runner.labels == repair)
    }

    // MARK: Learning without an event on this Mac

    @Test func learningOnItsOwnNeitherResetsNorReconnects() async {
        let rig = Rig()
        await rig.learn()
        #expect(rig.runner.labels == ["diarchy-lan-learn"])
        #expect(rig.reported.all.isEmpty)
    }

    @Test func addressesLearnedOnTheirOwnAreRenderedAndTheLinkMovesToThem() async {
        let rig = Rig(learn: ok("changed=1\n"))
        await rig.learn()
        #expect(rig.runner.labels == ["diarchy-lan-learn", "diarchy-kvm-configure"] + relink)
        #expect(rig.reported.all == [ConnectionRecovery(addressesChanged: true)])
    }

    @Test func theConnectionIsNotDroppedUnderARunningOperation() async {
        let rig = Rig(learn: ok("changed=1\n"))
        let parked = OneShot()
        await rig.connection.observeWaiting { parked.fire() }
        await rig.connection.hold()
        await rig.monitor.refreshAddresses()
        await parked.wait()
        // What was learned is reported at once; only the connection waits.
        #expect(rig.reported.all == [ConnectionRecovery(addressesChanged: true)])
        #expect(rig.runner.labels == ["diarchy-lan-learn", "diarchy-kvm-configure"])
        await rig.connection.release()
        await rig.monitor.settled()
        #expect(rig.runner.labels == ["diarchy-lan-learn", "diarchy-kvm-configure"] + relink)
    }

    @Test func aWaitingReconnectDoesNotHoldBackARepair() async {
        let rig = Rig(learn: ok("changed=1\n"))
        let parked = OneShot()
        await rig.connection.observeWaiting { parked.fire() }
        await rig.connection.hold()
        await rig.monitor.refreshAddresses()
        await parked.wait()
        await rig.monitor.didWake()
        await rig.endNap()
        _ = await rig.nextRecovery()  // the learning's
        _ = await rig.nextRecovery()  // the repair's
        let held = ["diarchy-lan-learn", "diarchy-kvm-configure", "diarchy-link reconnect", "diarchy-lan-learn",
            "diarchy-kvm-configure"]
        #expect(rig.runner.labels == held)
        await rig.connection.release()
        await rig.monitor.settled()
        // Everything that waited is served by one reset and reconnect.
        #expect(rig.runner.labels == held + relink)
    }

    @Test func aNetworkEventReconnectsTheLinkButDoesNotDropTheConnectionUnderARunningOperation() async {
        let rig = Rig()
        let parked = OneShot()
        await rig.connection.observeWaiting { parked.fire() }
        await rig.connection.hold()
        await rig.monitor.didWake()
        await rig.endNap()
        _ = await rig.nextRecovery()
        await parked.wait()
        #expect(rig.runner.labels == ["diarchy-link reconnect", "diarchy-lan-learn"])
        await rig.connection.release()
        await rig.monitor.settled()
        #expect(rig.runner.labels == ["diarchy-link reconnect", "diarchy-lan-learn", "diarchy-ssh --reset"])
    }

    @Test(arguments: [ok("changed=0\n"), ok(stderr: "diarchy-lan-learn: could not ask the host\n", exit: 1)])
    func aFailedRenderingIsTriedAgainAtTheNextLearning(nextLearning: Result<CommandResult, CommandError>) async {
        let rig = Rig(learn: ok("changed=1\n"), configure: ok(stderr: "diarchy-kvm-configure: boom\n", exit: 1))
        await rig.learn()
        rig.runner.fake.clearRules()
        rig.runner.fake.when("diarchy-lan-learn", [], return: nextLearning)
        rig.runner.fake.when("diarchy-kvm-configure", [], return: ok())
        rig.clock.advance(by: .seconds(601))
        await rig.learn()
        #expect(rig.reported.all.last == ConnectionRecovery(addressesChanged: true))
        rig.clock.advance(by: .seconds(601))
        await rig.learn()
        #expect(rig.runner.labels.filter { $0 == "diarchy-kvm-configure" }.count == 2)
    }

    @Test func addressesAreLearnedAgainOnceTheyAreMoreThanTenMinutesOld() async {
        let rig = Rig()
        await rig.learn()
        rig.clock.advance(by: .seconds(600))
        await rig.learn()
        #expect(rig.runner.labels == ["diarchy-lan-learn"])
        rig.clock.advance(by: .seconds(1))
        await rig.learn()
        #expect(rig.runner.labels == ["diarchy-lan-learn", "diarchy-lan-learn"])
    }

    @Test func aFailedLearningIsSilentAndTriedAgainNextTime() async {
        let rig = Rig(learn: ok(stderr: "diarchy-lan-learn: could not ask the host\n", exit: 1))
        await rig.learn()
        await rig.learn()
        #expect(rig.runner.labels == ["diarchy-lan-learn", "diarchy-lan-learn"])
        #expect(rig.reported.all.isEmpty)
    }

    @Test func aRepairThatLearnedTheAddressesLeavesThemFresh() async {
        let rig = Rig()
        await rig.monitor.didWake()
        await rig.endNap()
        await rig.monitor.settled()
        await rig.learn()
        #expect(rig.runner.labels == repair)
    }

    @Test func aMenuOpenedDuringARepairLearnsNothingOfItsOwn() async {
        let rig = Rig()
        let gate = rig.runner.gate("diarchy-ssh --reset")
        await rig.monitor.didWake()
        await rig.endNap()
        await gate.arrived.wait()
        await rig.monitor.refreshAddresses()
        gate.released.fire()
        await rig.monitor.settled()
        #expect(rig.runner.labels == repair)
    }

    @Test func aWakeDuringALearningRepairsAfterwards() async {
        let rig = Rig()
        let gate = rig.runner.gate("diarchy-lan-learn")
        await rig.monitor.refreshAddresses()
        await gate.arrived.wait()
        await rig.monitor.didWake()
        await rig.monitor.refreshAddresses()
        gate.released.fire()
        await rig.endNap()
        await rig.monitor.settled()
        #expect(rig.runner.labels == ["diarchy-lan-learn"] + repair)
    }

    @Test func settledReturnsOnlyWhenTheRepairFinished() async {
        let rig = Rig()
        let gate = rig.runner.gate("diarchy-lan-learn")
        await rig.monitor.didWake()
        await rig.endNap()
        await gate.arrived.wait()
        let done = OneShot()
        let waiter = Task {
            await rig.monitor.settled()
            done.fire()
            return rig.runner.labels
        }
        gate.released.fire()
        await done.wait()
        #expect(await waiter.value == repair)
        #expect(await rig.nextRecovery() != nil)
    }
}
