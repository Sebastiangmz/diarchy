import Foundation
import Testing

@testable import DiarchyCore

/// A helper written in shell: it logs what it starts with and what it reads, and answers each line with a status whose
/// `taken` counts the lines of this run, so a test knows the line is in the log. `give_back_all` makes it crash.
/// Files beside it change how it behaves: `mute` (no answers), `hang` (ignores the end of its input and SIGTERM),
/// `notices` (says one as it starts and one as it ends). Told that window passing is off, it says `off` and, having
/// nothing to give back, nothing to a `suspend`.
private let scriptedHelper = #"""
    #!/bin/sh
    dir=$(dirname "$0")
    [ -e "$dir/hang" ] && trap '' TERM
    status() {
        printf '{"state":"%s","message":"","taken":%d,"sent":0,"can_record_screen":true,"can_control":true,%s}\n' "$1" "$2" \
            '"shortcut_problem":"","files":{"state":"off","message":"","transfers":[]}'
    }
    notice() {
        [ -e "$dir/notices" ] && printf '{"notice":{"title":"%s","body":"In Drop."}}\n' "$1"
    }
    echo started >>"$dir/log"
    notice Started
    status connecting 0
    n=0
    windows=on
    while IFS= read -r line; do
        printf '%s\n' "$line" >>"$dir/log"
        n=$((n + 1))
        case $line in
            *'"give_back_all"'*) exit 3 ;;
            *'"windows":false'*) windows=off ;;
            *'"suspend"'*) [ $windows = off ] && continue; state=suspended ;;
            *) state=ready ;;
        esac
        [ $windows = off ] && state=off
        [ -e "$dir/mute" ] || status "$state" "$n"
    done
    notice Ended
    echo ended >>"$dir/log"
    [ -e "$dir/hang" ] && exec sleep 600
    exit 0
    """#

private final class FakeClock: @unchecked Sendable {  // `lock` guards `current`
    private let lock = NSLock()
    private var current = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { current } }
    func advance(by duration: Duration) { lock.withLock { current = current.advanced(by: duration) } }
}

private final class Rig {
    let directory: URL
    let controller: WindowsHelperController
    let sleeper = ManualSleeper()
    let clock = FakeClock()
    private let changes: AsyncStream<WindowsHelperSnapshot?>
    let notices: AsyncStream<String>

    init(executable: String? = nil) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diarchy-helper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("helper")
        try scriptedHelper.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let path = executable ?? script.path
        let (changes, continuation) = AsyncStream.makeStream(of: WindowsHelperSnapshot?.self)
        self.changes = changes
        let (notices, noticed) = AsyncStream.makeStream(of: String.self)
        self.notices = notices
        let sleeper = sleeper
        let clock = clock
        controller = WindowsHelperController(
            launch: { try WindowsHelperProcess.launch(executable: path, onLine: $0) },
            onChange: { continuation.yield($0) }, onNotice: { noticed.yield($0.title) }, sleep: { await sleeper.sleep($0) }, now: { clock.now })
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func flag(_ name: String) throws { try Data().write(to: directory.appendingPathComponent(name)) }

    /// The first change not consumed yet that satisfies `predicate`.
    @discardableResult
    func change(where predicate: (WindowsHelperSnapshot?) -> Bool) async -> WindowsHelperSnapshot? {
        for await snapshot in changes where predicate(snapshot) { return snapshot }
        Issue.record("the changes ended")
        return nil
    }

    /// The status in which the helper has read `lines` lines.
    @discardableResult
    func heard(_ lines: Int, state: WindowsHelperStatus.State = .ready) async -> WindowsHelperSnapshot? {
        await change { $0?.status?.taken == lines && $0?.status?.state == state }
    }

    var log: [String] {
        let text = (try? String(contentsOf: directory.appendingPathComponent("log"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    /// The log with the commands decoded; `started` and `ended` stay words.
    func entries() throws -> [Entry] {
        try log.map { line in
            line.hasPrefix("{")
                ? .command(try JSONDecoder().decode(WindowsHelperCommand.self, from: Data(line.utf8))) : .word(line)
        }
    }

    enum Entry: Equatable {
        case word(String)
        case command(WindowsHelperCommand)
    }

    /// Crashes the running helper and returns the pause before the next start.
    func crash() async -> (Duration, OneShot)? {
        await controller.send(.giveBackAll)
        await change { $0?.stopped == true }
        return await sleeper.nextNap()
    }
}

private let left = WindowsHelperSettings(hostSide: .left, kvm: false, windows: true, files: true)
private let leftCommand = Rig.Entry.command(.settings(hostSide: "left", kvm: false, windows: true, files: true))

@Suite(.timeLimit(.minutes(1))) struct WindowsHelperControllerTests {
    @Test func startsTheHelperWithTheSettingsAndPublishesWhatItSays() async throws {
        let rig = try Rig()
        await rig.controller.configure(left)
        let snapshot = await rig.heard(1)
        #expect(snapshot?.stopped == false)
        #expect(snapshot?.status?.canRecordScreen == true)
        #expect(try rig.entries() == [.word("started"), leftCommand])
    }

    @Test func settingsAreSentOnlyWhenTheyChange() async throws {
        let rig = try Rig()
        await rig.controller.configure(left)
        await rig.controller.configure(left)
        await rig.controller.configure(WindowsHelperSettings(hostSide: .top, kvm: true, windows: true, files: true))
        await rig.heard(2)
        #expect(
            try rig.entries() == [.word("started"), leftCommand, .command(.settings(hostSide: "top", kvm: true, windows: true, files: true))])
    }

    @Test func aHelperThatEndsIsStartedAgainAfterGrowingPausesUpToAMinute() async throws {
        let rig = try Rig()
        await rig.controller.configure(left)
        var pauses: [Duration] = []
        for _ in 1...8 {
            await rig.heard(1)
            let nap = try #require(await rig.crash())
            pauses.append(nap.0)
            nap.1.fire()
        }
        #expect(pauses == [1, 2, 4, 8, 16, 32, 60, 60].map { Duration.seconds($0) })
        await rig.heard(1)
        #expect(rig.log.filter { $0 == "started" }.count == 9)
    }

    @Test func aHelperThatRanForAMinuteIsStartedAgainAfterOneSecond() async throws {
        let rig = try Rig()
        await rig.controller.configure(left)
        await rig.heard(1)
        try #require(await rig.crash()).1.fire()
        await rig.heard(1)
        rig.clock.advance(by: .seconds(61))
        #expect(try #require(await rig.crash()).0 == .seconds(1))
    }

    @Test func aHelperThatCannotBeStartedIsTriedAgain() async throws {
        let rig = try Rig(executable: "/nonexistent/helper")
        await rig.controller.configure(left)
        await rig.change { $0?.stopped == true }
        #expect(try #require(await rig.sleeper.nextNap()).0 == .seconds(1))
    }

    @Test func offEndsTheHelperThroughItsInput() async throws {
        let rig = try Rig()
        await rig.controller.configure(left)
        await rig.heard(1)
        await rig.controller.configure(nil)
        await rig.change { $0 == nil }
        #expect(rig.log.last == "ended")
        #expect(rig.log.filter { $0 == "started" }.count == 1)
    }

    @Test func aHelperThatDoesNotEndIsKilled() async throws {
        let rig = try Rig()
        try rig.flag("hang")
        await rig.controller.configure(left)
        await rig.heard(1)
        let controller = rig.controller
        async let ended: Void = controller.configure(nil)
        try #require(await rig.sleeper.nap(of: .seconds(5))).fire()  // its time to leave by itself
        try #require(await rig.sleeper.nap(of: .seconds(2))).fire()  // SIGTERM ignored: SIGKILL
        await ended  // returns only once the helper is gone
    }

    @Test func turningOffWhileWaitingToStartAgainStartsNothing() async throws {
        let rig = try Rig()
        await rig.controller.configure(left)
        await rig.heard(1)
        let nap = try #require(await rig.crash())
        await rig.controller.configure(nil)
        nap.1.fire()
        await rig.controller.configure(left)
        await rig.heard(1)
        #expect(rig.log.filter { $0 == "started" }.count == 2)
    }

    @Test func restartingReplacesTheRunningHelperWithoutAPause() async throws {
        let rig = try Rig()
        await rig.controller.configure(left)
        await rig.heard(1)
        await rig.controller.restart()
        await rig.heard(1)
        #expect(
            try rig.entries() == [.word("started"), leftCommand, .word("ended"), .word("started"), leftCommand])
    }

    @Test func suspendReturnsOnceTheHelperSaysItIsSuspended() async throws {
        let rig = try Rig()
        await rig.controller.configure(left)
        await rig.heard(1)
        await rig.controller.suspend(reason: "Streaming is running.")
        #expect(await rig.controller.snapshot?.status?.state == .suspended)
        #expect(try rig.entries().last == .command(.suspend(reason: "Streaming is running.")))
    }

    @Test func suspendWaitsFiveSecondsAtMost() async throws {
        let rig = try Rig()
        try rig.flag("mute")
        await rig.controller.configure(left)
        let controller = rig.controller
        async let suspended: Void = controller.suspend(reason: "Streaming is running.")
        try #require(await rig.sleeper.nap(of: .seconds(5))).fire()
        await suspended
    }

    @Test func suspendDoesNotWaitForAHelperThatEnds() async throws {
        let rig = try Rig()
        try rig.flag("mute")
        await rig.controller.configure(left)
        let controller = rig.controller
        async let suspended: Void = controller.suspend(reason: "Streaming is running.")
        _ = await rig.sleeper.nap(of: .seconds(5))  // still parked: only the helper's end can finish the wait
        await rig.controller.send(.giveBackAll)
        await suspended
    }

    /// A helper that has no windows to give back never says `suspended`: waiting for it would hold every stream back.
    @Test(arguments: [true, false])
    func suspendDoesNotWaitWhileWindowPassingIsOff(helperHasSpoken: Bool) async throws {
        let rig = try Rig()
        await rig.controller.configure(WindowsHelperSettings(hostSide: .left, kvm: false, windows: false, files: true))
        if helperHasSpoken { await rig.heard(1, state: .off) }
        await rig.controller.suspend(reason: "Streaming is running.")
        await rig.controller.resume()
        await rig.heard(3, state: .off)
        // It is told all the same, for when windows are switched on while the stream runs.
        #expect(try rig.entries().suffix(2) == [.command(.suspend(reason: "Streaming is running.")), .command(.resume)])
    }

    @Test func noticesArePassedOnAlsoFromAHelperThatIsEnding() async throws {
        let rig = try Rig()
        try rig.flag("notices")
        await rig.controller.configure(left)
        await rig.heard(1)
        await rig.controller.configure(nil)
        var said: [String] = []
        for await title in rig.notices {
            said.append(title)
            if said.count == 2 { break }
        }
        #expect(said == ["Started", "Ended"])
    }

    @Test func suspendWithoutAHelperReturnsAtOnce() async throws {
        let rig = try Rig()
        await rig.controller.suspend(reason: "Streaming is running.")
    }

    @Test func aHelperStartedWhileSuspendedIsSuspendedAtOnce() async throws {
        let rig = try Rig()
        await rig.controller.suspend(reason: "Streaming is running.")
        await rig.controller.configure(left)
        await rig.heard(2, state: .suspended)
        #expect(
            try rig.entries() == [
                .word("started"), leftCommand, .command(.suspend(reason: "Streaming is running.")),
            ])
        try #require(await rig.crash()).1.fire()
        await rig.heard(2, state: .suspended)
    }

    @Test func resumeEndsTheSuspensionAndTheNextSuspendWaitsAgain() async throws {
        let rig = try Rig()
        await rig.controller.configure(left)
        await rig.heard(1)
        await rig.controller.suspend(reason: "Streaming is running.")
        await rig.controller.resume()
        #expect(await rig.controller.snapshot?.status?.state != .suspended)
        await rig.heard(3)
        await rig.controller.suspend(reason: "Streaming is running.")
        #expect(
            try rig.entries().suffix(3) == [
                .command(.suspend(reason: "Streaming is running.")), .command(.resume),
                .command(.suspend(reason: "Streaming is running.")),
            ])
        // A helper started after `resume` is not suspended.
        await rig.controller.resume()
        await rig.controller.restart()
        await rig.heard(1)
        #expect(try rig.entries().suffix(2) == [.word("started"), leftCommand])
    }
}

// MARK: - When the helper runs

private func checklist(_ overrides: [StepID: StepState] = [:]) -> ChecklistResult {
    ChecklistResult(
        steps: StepID.allCases.map { ChecklistStep(id: $0, state: overrides[$0] ?? .ok, message: "") }, config: nil,
        probe: nil)
}

private func configuration(windows: Bool = true, link: Bool = true) -> DiarchyConfig {
    var config = DiarchyConfig(sshUser: "alice", lanHost: "192.0.2.10")
    config.kvmSide = .top
    config.windowsEnabled = windows
    config.linkEnabled = link
    return config
}

@Suite struct WindowsHelperSettingsTests {
    @Test func theHelperGetsTheSideAndWhetherKVMIsOn() {
        #expect(
            WindowsHelperSettings(config: configuration(), checklist: checklist(), mode: .kvm)
                == WindowsHelperSettings(hostSide: .top, kvm: true, windows: true, files: true))
        #expect(
            WindowsHelperSettings(config: configuration(), checklist: checklist(), mode: .streaming)
                == WindowsHelperSettings(hostSide: .top, kvm: false, windows: true, files: true))
    }

    @Test(arguments: [(true, true), (true, false), (false, true), (false, false)])
    func theHelperRunsForWindowsAndForFiles(windows: Bool, link: Bool) {
        let settings = WindowsHelperSettings(
            config: configuration(windows: windows, link: link), checklist: checklist(), mode: .kvm)
        #expect(
            settings
                == (windows || link
                    ? WindowsHelperSettings(hostSide: .top, kvm: true, windows: windows, files: link) : nil))
    }

    /// Only what the two SSH sessions need: components, configuration and the confirmed host key.
    @Test func aPendingPairingOrAnAbsentHostDoesNotKeepItOff() {
        let steps: [StepID: StepState] = [.ssh: .failed, .agent: .pending, .pairing: .pending]
        #expect(WindowsHelperSettings(config: configuration(), checklist: checklist(steps), mode: .off) != nil)
    }

    @Test(arguments: [
        (nil, checklist()),
        (configuration(), nil),
        (configuration(), checklist([.components: .actionRequired])),
        (configuration(), checklist([.configuration: .failed])),
        (configuration(), checklist([.hostKey: .actionRequired])),
    ] as [(DiarchyConfig?, ChecklistResult?)])
    func itIsOff(config: DiarchyConfig?, checklist: ChecklistResult?) {
        #expect(WindowsHelperSettings(config: config, checklist: checklist, mode: .off) == nil)
    }
}

// MARK: - The menu row

private func running(
    _ state: WindowsHelperStatus.State, message: String = "", taken: Int = 0, sent: Int = 0
) -> WindowsHelperSnapshot {
    WindowsHelperSnapshot(
        status: WindowsHelperStatus(
            state: state, message: message, taken: taken, sent: sent, canRecordScreen: true, canControl: true),
        stopped: false)
}

@Suite struct WindowsPresentationTests {
    @Test(arguments: [
        (running(.connecting), "Connecting to the host…", false),
        (running(.ready), "Ready", false),
        (running(.ready, taken: 1), "1 host window on this Mac", true),
        (running(.ready, taken: 3), "3 host windows on this Mac", true),
        (running(.ready, sent: 1), "1 Mac window on the host", true),
        (running(.ready, taken: 2, sent: 2), "2 host windows on this Mac, 2 Mac windows on the host", true),
        (running(.locked), "Unlock the host to pass windows.", false),
        (running(.suspended, message: "Streaming is running."), "Paused. Streaming is running.", false),
        (running(.unavailable, message: "Update Diarchy on the host"), "Update Diarchy on the host", false),
        (running(.connecting, taken: 1), "Connecting to the host…", true),
        (WindowsHelperSnapshot(status: nil, stopped: false), "Starting…", false),
        (WindowsHelperSnapshot(status: nil, stopped: true), "Stopped. Starting it again…", false),
    ])
    func saysWhatTheWindowsAreDoing(snapshot: WindowsHelperSnapshot, text: String, away: Bool) {
        let row = WindowsPresentation(snapshot)
        #expect(row.text == text)
        #expect(row.windowsAway == away)
    }

    @Test func onlyWhatTheUserCanFixIsMarked() {
        #expect(WindowsPresentation(running(.unavailable, message: "No")).tone == .attention)
        #expect(WindowsPresentation(WindowsHelperSnapshot(status: nil, stopped: true)).tone == .attention)
        #expect(WindowsPresentation(running(.ready)).tone == .active)
        #expect(WindowsPresentation(running(.locked)).tone == .inactive)
    }
}
