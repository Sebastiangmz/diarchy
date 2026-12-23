import Foundation
import Testing

@testable import DiarchyCore

private func ok(_ stdout: String = "") -> Result<CommandResult, CommandError> {
    .success(CommandResult(exitCode: 0, stdout: stdout, stderr: ""))
}

private let hostStreamStop = "diarchy-ssh -- ~/.local/bin/diarchy-host stream stop"

/// A controller and a gate that shares its connection, with every command succeeding.
private struct Rig {
    let runner = GatedRunner()
    let connection = ConnectionGate()
    let child = FakeChildProcess()
    let controller: ModeController

    init(hostStops: Bool = true) {
        if !hostStops {
            runner.fake.when(
                { $0.arguments.contains("stop") },
                return: .success(CommandResult(exitCode: 255, stderr: "diarchy-ssh: unreachable\n")))
        }
        runner.fake.when("diarchy-kvm", ["status"], return: ok("Diarchy KVM: disabled\n"))
        runner.fake.when({ _ in true }, return: ok(Fixtures.streamStart + "\n"))
        runner.fake.whenSpawn("diarchy-stream", returns: child)
        let paths = Paths(home: URL(fileURLWithPath: "/tmp/diarchy-home"), payload: nil)
        controller = ModeController(
            paths: paths, runner: runner, agent: HostAgentClient(runner: runner, paths: paths),
            isExecutable: { _ in true }, connection: connection)
    }

    /// Asks for a drop and returns once it either ran or is waiting. `done` fires when it ran.
    func askForDrop() async -> (parked: Bool, ran: Flag, task: Task<Void, Never>) {
        let answered = OneShot()
        let ran = Flag()
        let parked = Flag()
        await connection.observeWaiting {
            parked.set()
            answered.fire()
        }
        let task = Task {
            await connection.drop {
                ran.set()
                answered.fire()
            }
        }
        await answered.wait()
        return (parked.isSet, ran, task)
    }
}

private final class Flag: @unchecked Sendable {  // `lock` guards `value`
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

@Suite(.timeLimit(.minutes(1))) struct ConnectionGateTests {
    @Test func anIdleConnectionIsDroppedAtOnce() async {
        let drop = await Rig().askForDrop()
        #expect(!drop.parked)
    }

    @Test func theDropWaitsForTheLastHolder() async {
        let rig = Rig()
        await rig.connection.hold()
        await rig.connection.hold()
        let drop = await rig.askForDrop()
        #expect(drop.parked)
        await rig.connection.release()
        #expect(!drop.ran.isSet)
        await rig.connection.release()
        await drop.task.value
        #expect(drop.ran.isSet)
    }

    @Test func aHoldAskedForDuringADropWaitsForIt() async {
        let connection = ConnectionGate()
        let dropping = OneShot()
        let finish = OneShot()
        let parked = OneShot()
        let held = Flag()
        let drop = Task {
            await connection.drop {
                dropping.fire()
                await finish.wait()
            }
        }
        await dropping.wait()
        await connection.observeWaiting { parked.fire() }
        let holder = Task {
            await connection.hold()
            held.set()
        }
        await parked.wait()
        #expect(!held.isSet)
        finish.fire()
        await drop.value
        await holder.value
        #expect(held.isSet)
    }

    @Test func aStreamStartHoldsTheConnection() async {
        let rig = Rig()
        let gate = rig.runner.gate(
            "diarchy-ssh -- ~/.local/bin/diarchy-host stream start --output auto --mode 1920x1080@60 --scale 1 "
                + "--audio on")
        let start = Task { await rig.controller.setMode(.streaming) }
        await gate.arrived.wait()
        let drop = await rig.askForDrop()
        #expect(drop.parked)
        gate.released.fire()
        _ = await start.value
        await drop.task.value
    }

    @Test func aStreamStopHoldsTheConnection() async {
        let rig = Rig()
        _ = await rig.controller.setMode(.streaming)
        let gate = rig.runner.gate(hostStreamStop)
        rig.child.exit(code: 0)  // Moonlight quit: the controller stops the host stream on its own
        await gate.arrived.wait()
        let drop = await rig.askForDrop()
        #expect(drop.parked)
        gate.released.fire()
        await drop.task.value
    }

    @Test func aRetriedStreamStopHoldsTheConnection() async {
        let rig = Rig(hostStops: false)
        _ = await rig.controller.setMode(.streaming)
        _ = await rig.controller.setMode(.off)  // the stop fails and stays pending
        let gate = rig.runner.gate(hostStreamStop)
        let refresh = Task { await rig.controller.refresh() }
        await gate.arrived.wait()
        let drop = await rig.askForDrop()
        #expect(drop.parked)
        gate.released.fire()
        _ = await refresh.value
        await drop.task.value
    }
}
