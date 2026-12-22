import Foundation
import Testing

@testable import DiarchyCore

private func ok(_ stdout: String = "", stderr: String = "", exit: Int32 = 0) -> Result<CommandResult, CommandError> {
    .success(CommandResult(exitCode: exit, stdout: stdout, stderr: stderr))
}

private let onLine = "Diarchy Link: on (clipboard: on, files: on)\n"
private let connectedStatus = LinkStatus(state: .on, clipboard: .on, files: .on)

private func makeLink(
    status: String = onLine, on: Result<CommandResult, CommandError> = ok(),
    installed: @escaping @Sendable (String) -> Bool = { _ in true }
) -> (GatedRunner, LinkController) {
    let runner = GatedRunner()
    runner.fake.when("diarchy-link", ["on"], return: on)
    runner.fake.when("diarchy-link", ["off"], return: ok())
    runner.fake.when("diarchy-link", ["reconnect"], return: ok())
    runner.fake.when("diarchy-link", ["status"], return: ok(status, exit: status == onLine ? 0 : 1))
    runner.fake.when("diarchy-ssh", ["--reset"], return: ok())
    let paths = Paths(home: URL(fileURLWithPath: "/tmp/diarchy-home"), payload: nil)
    return (runner, LinkController(paths: paths, runner: runner, isExecutable: installed))
}

@Suite(.timeLimit(.minutes(1))) struct LinkStatusParseTests {
    @Test(arguments: [
        ("Diarchy Link: on (clipboard: on, files: on)", LinkStatus(state: .on, clipboard: .on, files: .on)),
        (
            "Diarchy Link: connecting (clipboard: connecting, files: connecting)",
            LinkStatus(state: .connecting, clipboard: .connecting, files: .connecting)
        ),
        (
            "Diarchy Link: degraded (clipboard: crashed, files: on)\nextra detail",
            LinkStatus(state: .degraded, clipboard: .crashed, files: .on)
        ),
        (
            "Diarchy Link: outdated (clipboard: outdated, files: absent)",
            LinkStatus(state: .outdated, clipboard: .outdated, files: .absent)
        ),
        ("Diarchy Link: off (clipboard: off, files: off)", LinkStatus(state: .off, clipboard: .off, files: .off)),
    ])
    func readsTheStatusLine(output: String, expected: LinkStatus) {
        #expect(LinkStatus(output: output) == expected)
    }

    @Test(arguments: [
        "", "hello", "Diarchy Link: on", "Diarchy Link: sideways (clipboard: on, files: on)",
        "Diarchy Link: on (clipboard: on)", "Diarchy KVM: enabled",
    ])
    func refusesAnythingElse(output: String) {
        #expect(LinkStatus(output: output) == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct LinkControllerTests {
    @Test func enabledTurnsTheLinkOnAndReadsItsStatus() async {
        let (runner, link) = makeLink()
        let snapshot = await link.apply(enabled: true)
        #expect(runner.labels == ["diarchy-link on", "diarchy-link status"])
        #expect(snapshot == LinkSnapshot(installed: true, status: connectedStatus))
    }

    @Test func disabledTurnsItOff() async {
        let (runner, link) = makeLink(status: "Diarchy Link: off (clipboard: off, files: off)\n")
        let snapshot = await link.apply(enabled: false)
        #expect(runner.labels == ["diarchy-link off", "diarchy-link status"])
        #expect(snapshot.status?.state == .off)
    }

    @Test func aWaitingLinkIsNotAnError() async {
        let (_, link) = makeLink(status: "Diarchy Link: connecting (clipboard: connecting, files: connecting)\n")
        let snapshot = await link.apply(enabled: true)
        #expect(snapshot.error == nil)
        #expect(snapshot.status?.state == .connecting)
    }

    @Test func aFailedSwitchSaysWhyAndStillReportsTheStatus() async {
        let (_, link) = makeLink(
            status: "Diarchy Link: off (clipboard: off, files: off)\n",
            on: ok(stderr: "diarchy-link: cannot start the bridge\n", exit: 1))
        let snapshot = await link.apply(enabled: true)
        #expect(snapshot.error == "diarchy-link: cannot start the bridge")
        #expect(snapshot.status?.state == .off)
    }

    @Test func unreadableStatusOutputIsAnError() async {
        let (_, link) = makeLink(status: "boom\n")
        let snapshot = await link.status()
        #expect(snapshot.status == nil)
        #expect(snapshot.error == "diarchy-link status: unrecognized output: boom")
    }

    @Test func nothingRunsWithoutTheScript() async {
        let (runner, link) = makeLink(installed: { _ in false })
        let snapshot = await link.apply(enabled: true)
        #expect(snapshot == LinkSnapshot(installed: false))
        #expect(runner.labels.isEmpty)
    }

    @Test func switchesApplyInTheOrderTheyWereMade() async {
        let (runner, link) = makeLink()
        let gate = runner.gate("diarchy-link on")
        async let first = link.apply(enabled: true)
        await gate.arrived.wait()
        async let second = link.apply(enabled: false)
        gate.released.fire()
        _ = await (first, second)
        #expect(
            runner.labels == ["diarchy-link on", "diarchy-link status", "diarchy-link off", "diarchy-link status"])
    }

    @Test(arguments: [true, false])
    func restartingDropsTheSharedConnectionAndStartsTheLinkAgain(enabled: Bool) async {
        let (runner, link) = makeLink()
        _ = await link.restart(enabled: enabled)
        #expect(
            runner.labels == ["diarchy-ssh --reset", "diarchy-link off"]
                + (enabled ? ["diarchy-link on"] : []) + ["diarchy-link status"])
    }

    @Test func aChangedHostDropsTheSharedConnectionAndReconnects() async {
        let (runner, link) = makeLink()
        _ = await link.connectionChanged(enabled: true)
        #expect(
            runner.labels
                == ["diarchy-ssh --reset", "diarchy-link reconnect", "diarchy-link on", "diarchy-link status"])
    }
}

@Suite struct LinkPresentationTests {
    private func row(
        enabled: Bool = true, state: LinkState, clipboard: LinkPartState, files: LinkPartState
    ) -> LinkPresentation {
        LinkPresentation(
            enabled: enabled,
            snapshot: LinkSnapshot(
                installed: true, status: LinkStatus(state: state, clipboard: clipboard, files: files)))
    }

    @Test func connectedAndWaitingAreCalm() {
        #expect(row(state: .on, clipboard: .on, files: .on) == LinkPresentation(text: "Connected", tone: .active))
        #expect(
            row(state: .connecting, clipboard: .connecting, files: .connecting)
                == LinkPresentation(text: "Waiting for the host…", tone: .inactive))
        #expect(row(enabled: false, state: .off, clipboard: .off, files: .off)
            == LinkPresentation(text: "Off", tone: .inactive))
    }

    @Test(arguments: [
        (LinkState.degraded, LinkPartState.crashed, LinkPartState.on, "Clipboard stopped. Switch off and on."),
        (.degraded, .on, .crashed, "Files stopped. Switch off and on."),
        (.degraded, .on, .connecting, "Clipboard connected, files waiting"),
        (.degraded, .connecting, .on, "Files connected, clipboard waiting"),
        (.outdated, .outdated, .on, "Host out of date. Install on the host in Settings."),
        (.absent, .absent, .absent, "Not installed. Run the install from Settings."),
        (.off, .off, .off, "Stopped. Switch off and on."),
    ])
    func problemsSayWhatToDo(state: LinkState, clipboard: LinkPartState, files: LinkPartState, text: String) {
        #expect(row(state: state, clipboard: clipboard, files: files) == LinkPresentation(text: text, tone: .attention))
    }

    @Test func anErrorWinsAndAMissingScriptAsksForTheInstall() {
        let failed = LinkSnapshot(installed: true, error: "boom")
        #expect(LinkPresentation(enabled: true, snapshot: failed) == LinkPresentation(text: "boom", tone: .error))
        #expect(
            LinkPresentation(enabled: true, snapshot: LinkSnapshot(installed: false))
                == LinkPresentation(text: "Not installed. Run the install from Settings.", tone: .attention))
        #expect(LinkPresentation(enabled: true, snapshot: nil) == LinkPresentation(text: "Checking…", tone: .busy))
    }
}
