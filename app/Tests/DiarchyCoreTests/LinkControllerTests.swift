import Foundation
import Testing

@testable import DiarchyCore

private func ok(_ stdout: String = "", stderr: String = "", exit: Int32 = 0) -> Result<CommandResult, CommandError> {
    .success(CommandResult(exitCode: exit, stdout: stdout, stderr: stderr))
}

private let onLine = "Diarchy Link: on (clipboard: on)\n"
private let connectedStatus = LinkStatus(state: .on, clipboard: .on)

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
        ("Diarchy Link: on (clipboard: on)", LinkStatus(state: .on, clipboard: .on)),
        ("Diarchy Link: connecting (clipboard: connecting)", LinkStatus(state: .connecting, clipboard: .connecting)),
        ("Diarchy Link: degraded (clipboard: crashed)\nextra detail", LinkStatus(state: .degraded, clipboard: .crashed)),
        ("Diarchy Link: outdated (clipboard: outdated)", LinkStatus(state: .outdated, clipboard: .outdated)),
        ("Diarchy Link: off (clipboard: off)", LinkStatus(state: .off, clipboard: .off)),
    ])
    func readsTheStatusLine(output: String, expected: LinkStatus) {
        #expect(LinkStatus(output: output) == expected)
    }

    @Test(arguments: [
        "", "hello", "Diarchy Link: on", "Diarchy Link: sideways (clipboard: on)",
        "Diarchy Link: on (clipboard: on, files: on)", "Diarchy KVM: enabled",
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
        let (runner, link) = makeLink(status: "Diarchy Link: off (clipboard: off)\n")
        let snapshot = await link.apply(enabled: false)
        #expect(runner.labels == ["diarchy-link off", "diarchy-link status"])
        #expect(snapshot.status?.state == .off)
    }

    @Test func aWaitingLinkIsNotAnError() async {
        let (_, link) = makeLink(status: "Diarchy Link: connecting (clipboard: connecting)\n")
        let snapshot = await link.apply(enabled: true)
        #expect(snapshot.error == nil)
        #expect(snapshot.status?.state == .connecting)
    }

    @Test func aFailedSwitchSaysWhyAndStillReportsTheStatus() async {
        let (_, link) = makeLink(
            status: "Diarchy Link: off (clipboard: off)\n",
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

private func helper(
    _ files: FilesStatus.State, message: String = "", canControl: Bool = true
) -> WindowsHelperSnapshot {
    WindowsHelperSnapshot(
        status: WindowsHelperStatus(
            state: .off, message: "", taken: 0, sent: 0, canRecordScreen: true, canControl: canControl,
            files: FilesStatus(state: files, message: message)),
        stopped: false)
}

@Suite struct LinkPresentationTests {
    private func row(
        _ clipboard: LinkPartState, _ helper: WindowsHelperSnapshot?, enabled: Bool = true
    ) -> LinkPresentation {
        let state: LinkState = clipboard == .crashed ? .degraded : LinkState(rawValue: clipboard.rawValue) ?? .degraded
        return LinkPresentation(
            enabled: enabled,
            snapshot: LinkSnapshot(installed: true, status: LinkStatus(state: state, clipboard: clipboard)),
            helper: helper)
    }

    @Test func connectedOnlyWhenTheClipboardAndTheFilesAre() {
        #expect(row(.on, helper(.ready)) == LinkPresentation(text: "Connected", tone: .active))
        #expect(
            row(.on, helper(.connecting)) == LinkPresentation(text: "Clipboard connected, files waiting", tone: .attention))
        #expect(
            row(.connecting, helper(.ready))
                == LinkPresentation(text: "Files connected, clipboard waiting", tone: .attention))
        #expect(
            row(.connecting, helper(.connecting))
                == LinkPresentation(text: "Waiting for the host…", tone: .inactive))
        #expect(row(.off, helper(.ready), enabled: false) == LinkPresentation(text: "Off", tone: .inactive))
    }

    /// Before the first word of the helper, and while the app holds it back for the setup.
    @Test func filesWaitWhileTheHelperHasNotSpoken() {
        let starting = WindowsHelperSnapshot(status: nil, stopped: false)
        #expect(row(.on, starting) == LinkPresentation(text: "Clipboard connected, files waiting", tone: .attention))
        #expect(row(.on, nil) == LinkPresentation(text: "Clipboard connected, files waiting", tone: .inactive))
        #expect(row(.connecting, nil) == LinkPresentation(text: "Waiting for the host…", tone: .inactive))
    }

    @Test(arguments: [LinkPartState.on, .connecting])
    func saysWhyFilesCannotCross(clipboard: LinkPartState) {
        let reason = "The file service is not running on the host. Install on the host again."
        #expect(
            row(clipboard, helper(.unavailable, message: reason)) == LinkPresentation(text: reason, tone: .attention))
        #expect(
            row(clipboard, WindowsHelperSnapshot(status: nil, stopped: true))
                == LinkPresentation(text: "Files stopped. Starting them again…", tone: .attention))
        let denied = row(clipboard, helper(.ready, canControl: false))
        #expect(denied.tone == .attention)
        #expect(denied.text == "To carry files over, allow Diarchy under \(ControlPermission.current.page).")
    }

    @Test(arguments: [
        (LinkPartState.crashed, "Clipboard stopped. Switch off and on."),
        (.outdated, "Host out of date. Install on the host in Settings."),
        (.absent, "Not installed. Run the install from Settings."),
        (.off, "Stopped. Switch off and on."),
    ])
    func aClipboardThatNeedsTheUserComesFirst(clipboard: LinkPartState, text: String) {
        let files = helper(.unavailable, message: "Update Diarchy on the host")
        #expect(row(clipboard, files) == LinkPresentation(text: text, tone: .attention))
    }

    @Test func anErrorWinsAndAMissingScriptAsksForTheInstall() {
        let failed = LinkSnapshot(installed: true, error: "boom")
        #expect(
            LinkPresentation(enabled: true, snapshot: failed, helper: helper(.ready))
                == LinkPresentation(text: "boom", tone: .error))
        #expect(
            LinkPresentation(enabled: true, snapshot: LinkSnapshot(installed: false), helper: nil)
                == LinkPresentation(text: "Not installed. Run the install from Settings.", tone: .attention))
        #expect(
            LinkPresentation(enabled: true, snapshot: nil, helper: nil)
                == LinkPresentation(text: "Checking…", tone: .busy))
    }
}
