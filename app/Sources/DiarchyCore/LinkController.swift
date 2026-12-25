import Foundation

/// The overall state of the link, from `diarchy-link status`.
public enum LinkState: String, Sendable { case on, connecting, degraded, off, absent, outdated }

/// The state of the clipboard. `on` means the host answered; `connecting` is normal while it is away.
public enum LinkPartState: String, Sendable { case on, connecting, crashed, off, absent, outdated }

/// What `diarchy-link` knows: the clipboard. Files cross through the windows helper, which tells of them itself.
public struct LinkStatus: Equatable, Sendable {
    public var state: LinkState
    public var clipboard: LinkPartState

    public init(state: LinkState, clipboard: LinkPartState) {
        self.state = state
        self.clipboard = clipboard
    }

    /// Reads `Diarchy Link: <state> (clipboard: <state>)` from the first line; `nil` for anything else.
    public init?(output: String) {
        let line = output.split(whereSeparator: \.isNewline).first ?? ""
        let pattern = /Diarchy Link: ([a-z]+) \(clipboard: ([a-z]+)\)/
        guard let match = line.wholeMatch(of: pattern),
            let state = LinkState(rawValue: String(match.1)),
            let clipboard = LinkPartState(rawValue: String(match.2))
        else { return nil }
        self.init(state: state, clipboard: clipboard)
    }
}

/// What is known about the link after the last command.
public struct LinkSnapshot: Equatable, Sendable {
    /// `diarchy-link` is on this Mac.
    public var installed: Bool
    public var status: LinkStatus?
    /// Why the last command failed; a host that is merely away is not an error.
    public var error: String?

    public init(installed: Bool, status: LinkStatus? = nil, error: String? = nil) {
        self.installed = installed
        self.status = status
        self.error = error
    }
}

/// The one line and tone of the menu's link row: the clipboard and the files, "Connected" only when both are.
public struct LinkPresentation: Equatable, Sendable {
    public var text: String
    public var tone: StatusLine.Tone

    public init(text: String, tone: StatusLine.Tone) {
        self.text = text
        self.tone = tone
    }

    private static let notInstalled = "Not installed. Run the install from Settings."
    private static let restart = "Switch off and on."

    /// `snapshot` is `nil` before the first answer. `enabled` is the switch. `helper` is the windows helper, which
    /// carries the files; `nil` while the app does not run it.
    public init(enabled: Bool, snapshot: LinkSnapshot?, helper: WindowsHelperSnapshot?) {
        if let error = snapshot?.error {
            self.init(text: error, tone: .error)
        } else if !enabled {
            self.init(text: "Off", tone: .inactive)
        } else if snapshot?.installed == false {
            self.init(text: Self.notInstalled, tone: .attention)
        } else if let status = snapshot?.status {
            self.init(clipboard: status.clipboard, helper: helper)
        } else {
            self.init(text: "Checking…", tone: .busy)
        }
    }

    private init(clipboard: LinkPartState, helper: WindowsHelperSnapshot?) {
        switch clipboard {
        case .off: self.init(text: "Stopped. \(Self.restart)", tone: .attention)
        case .outdated: self.init(text: "Host out of date. Install on the host in Settings.", tone: .attention)
        case .absent: self.init(text: Self.notInstalled, tone: .attention)
        case .crashed: self.init(text: "Clipboard stopped. \(Self.restart)", tone: .attention)
        case .on, .connecting:
            if let problem = Self.filesProblem(helper) {
                self.init(text: problem, tone: .attention)
                return
            }
            switch (clipboard == .on, helper?.status?.files.state == .ready) {
            case (true, true): self.init(text: "Connected", tone: .active)
            case (false, false): self.init(text: "Waiting for the host…", tone: .inactive)
            case (false, true): self.init(text: "Files connected, clipboard waiting", tone: .attention)
            // Without a helper the setup is not done, which the menu already says above.
            case (true, false):
                self.init(text: "Clipboard connected, files waiting", tone: helper == nil ? .inactive : .attention)
            }
        }
    }

    /// Why files cannot cross, when it takes more than waiting.
    private static func filesProblem(_ helper: WindowsHelperSnapshot?) -> String? {
        guard let helper else { return nil }
        guard let status = helper.status else { return helper.stopped ? "Files stopped. Starting them again…" : nil }
        switch status.files.state {
        case .unavailable: return status.files.message
        case .ready where !status.canControl:
            return "To carry files over, allow Diarchy under \(ControlPermission.current.page)."
        case .off, .connecting, .ready: return nil
        }
    }
}

/// Keeps `diarchy-link` as the configuration says. Commands run one at a time in the order they were asked for, so
/// quick toggles cannot overtake each other. It never touches the mode: the link is independent of KVM and
/// streaming.
public actor LinkController {
    private let paths: Paths
    private let runner: any CommandRunner
    private let isExecutable: @Sendable (String) -> Bool
    private var last: Task<LinkSnapshot, Never>?

    /// `on` waits for the local processes to start.
    private static let timeout: TimeInterval = 30

    public init(
        paths: Paths, runner: any CommandRunner,
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) {
        self.paths = paths
        self.runner = runner
        self.isExecutable = isExecutable
    }

    public func status() async -> LinkSnapshot { await enqueue([]) }

    /// `diarchy-link on` or `off`; both do nothing when the link already is that way.
    public func apply(enabled: Bool) async -> LinkSnapshot {
        await enqueue([(.link, enabled ? "on" : "off")])
    }

    /// After an install: a new shared connection, and the link stopped and started with the new files.
    public func restart(enabled: Bool) async -> LinkSnapshot {
        await enqueue([(.ssh, "--reset"), (.link, "off")] + (enabled ? [(.link, "on")] : []))
    }

    /// The host's address or login changed: the shared connection still goes to the old one, so drop it.
    public func connectionChanged(enabled: Bool) async -> LinkSnapshot {
        await enqueue([(.ssh, "--reset"), (.link, "reconnect"), (.link, enabled ? "on" : "off")])
    }

    private enum Script: String, Sendable {
        case link = "diarchy-link"
        case ssh = "diarchy-ssh"
    }

    private func enqueue(_ steps: [(Script, String)]) async -> LinkSnapshot {
        let previous = last
        let task = Task {
            _ = await previous?.value
            return await self.run(steps)
        }
        last = task
        return await task.value
    }

    private func run(_ steps: [(Script, String)]) async -> LinkSnapshot {
        var failure: String?
        for (script, argument) in steps where isExecutable(paths.localBin(script.rawValue)) {
            let result = await command(script.rawValue, argument)
            // Only the link's own failures belong in its row: a connection that cannot be dropped is not one.
            if script == .link, !result.succeeded { failure = result.firstErrorLine }
        }
        guard isExecutable(paths.localBin(Script.link.rawValue)) else { return LinkSnapshot(installed: false) }
        // `status` exits 1 for every state but `on`, so only its line counts.
        let result = await command(Script.link.rawValue, "status")
        let status = LinkStatus(output: result.stdout)
        if status == nil, failure == nil {
            failure = "diarchy-link status: unrecognized output: \(result.firstErrorLine)"
        }
        return LinkSnapshot(installed: true, status: status, error: failure)
    }

    private func command(_ name: String, _ argument: String) async -> CommandResult {
        do {
            return try await runner.run(
                executable: paths.localBin(name), arguments: [argument], environment: nil, stdin: nil,
                timeout: Self.timeout)
        } catch CommandError.launchFailed(_, let message) {
            return CommandResult(exitCode: 255, stderr: message)
        } catch CommandError.timedOut(let command) {
            return CommandResult(exitCode: 255, stderr: "\(command) did not respond in time")
        } catch {
            return CommandResult(exitCode: 255, stderr: String(describing: error))
        }
    }
}
