import Foundation
import Testing

@testable import DiarchyCore

private func ok(_ stdout: String = "", stderr: String = "", exit: Int32 = 0) -> Result<CommandResult, CommandError> {
    .success(CommandResult(exitCode: exit, stdout: stdout, stderr: stderr))
}

/// Every debounce sleep parks until the test ends it, so no test waits on a clock.
private final class ManualSleeper: Sendable {
    let naps: AsyncStream<(Duration, OneShot)>
    private let continuation: AsyncStream<(Duration, OneShot)>.Continuation

    init() { (naps, continuation) = AsyncStream.makeStream(of: (Duration, OneShot).self) }

    func sleep(_ duration: Duration) async {
        let wake = OneShot()
        continuation.yield((duration, wake))
        await wake.wait()
    }
}

private struct Rig {
    let runner = GatedRunner()
    let sleeper = ManualSleeper()
    let recoveries: AsyncStream<ConnectionRecovery>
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
        monitor = ConnectionMonitor(
            paths: Paths(home: URL(fileURLWithPath: "/tmp/diarchy-home"), payload: nil), runner: runner,
            isExecutable: installed, sleep: { await sleeper.sleep($0) },
            onRecovery: { continuation.yield($0) })
    }

    /// Ends the next debounce sleep and returns how long it was.
    @discardableResult
    func endNap() async -> Duration? {
        for await (duration, wake) in sleeper.naps {
            wake.fire()
            return duration
        }
        return nil
    }

    func nextRecovery() async -> ConnectionRecovery? {
        for await recovery in recoveries { return recovery }
        return nil
    }
}

private let repair = ["diarchy-ssh --reset", "diarchy-link reconnect", "diarchy-lan-learn"]

@Suite(.timeLimit(.minutes(1))) struct ConnectionMonitorTests {
    @Test func aWakeResetsTheConnectionReconnectsTheLinkAndLearnsAddresses() async {
        let rig = Rig()
        await rig.monitor.didWake()
        #expect(await rig.endNap() == .seconds(2))
        #expect(await rig.nextRecovery() == ConnectionRecovery(addressesChanged: false))
        #expect(rig.runner.labels == repair)
    }

    @Test func newAddressesRenderTheLanMouseConfiguration() async {
        let rig = Rig(learn: ok("changed=1\n"))
        await rig.monitor.didWake()
        await rig.endNap()
        #expect(await rig.nextRecovery() == ConnectionRecovery(addressesChanged: true))
        #expect(rig.runner.labels == repair + ["diarchy-kvm-configure"])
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
