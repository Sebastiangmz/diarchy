import Foundation

/// The overall state of the clipboard and files link, from `diarchy-link status`.
public enum LinkState: String, Sendable { case on, connecting, degraded, off, absent, outdated }

/// The state of one half of the link. `on` means the host answered; `connecting` is normal while it is away.
public enum LinkPartState: String, Sendable { case on, connecting, crashed, off, absent, outdated }

public struct LinkStatus: Equatable, Sendable {
    public var state: LinkState
    public var clipboard: LinkPartState
    public var files: LinkPartState

    public init(state: LinkState, clipboard: LinkPartState, files: LinkPartState) {
        self.state = state
        self.clipboard = clipboard
        self.files = files
    }

    /// Reads `Diarchy Link: <state> (clipboard: <state>, files: <state>)` from the first line; `nil` for anything
    /// else.
    public init?(output: String) {
        let line = output.split(whereSeparator: \.isNewline).first ?? ""
        let pattern = /Diarchy Link: ([a-z]+) \(clipboard: ([a-z]+), files: ([a-z]+)\)/
        guard let match = line.wholeMatch(of: pattern),
            let state = LinkState(rawValue: String(match.1)),
            let clipboard = LinkPartState(rawValue: String(match.2)),
            let files = LinkPartState(rawValue: String(match.3))
        else { return nil }
        self.init(state: state, clipboard: clipboard, files: files)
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

/// The one line and tone of the menu's link row.
public struct LinkPresentation: Equatable, Sendable {
    public var text: String
    public var tone: StatusLine.Tone

    public init(text: String, tone: StatusLine.Tone) {
        self.text = text
        self.tone = tone
    }

    private static let notInstalled = "Not installed. Run the install from Settings."
    private static let restart = "Switch off and on."

    /// `snapshot` is `nil` before the first answer. `enabled` is the switch.
    public init(enabled: Bool, snapshot: LinkSnapshot?) {
        if let error = snapshot?.error {
            self.init(text: error, tone: .error)
        } else if !enabled {
            self.init(text: "Off", tone: .inactive)
        } else if snapshot?.installed == false {
            self.init(text: Self.notInstalled, tone: .attention)
        } else if let status = snapshot?.status {
            self.init(status)
        } else {
            self.init(text: "Checking…", tone: .busy)
        }
    }

    private init(_ status: LinkStatus) {
        let parts = [status.clipboard, status.files]
        switch status.state {
        case .on: self.init(text: "Connected", tone: .active)
        case .connecting: self.init(text: "Waiting for the host…", tone: .inactive)
        case .off: self.init(text: "Stopped. \(Self.restart)", tone: .attention)
        case _ where parts.contains(.outdated):
            self.init(text: "Host out of date. Install on the host in Settings.", tone: .attention)
        case _ where parts.contains(.absent): self.init(text: Self.notInstalled, tone: .attention)
        case _ where status.clipboard == .crashed || status.clipboard == .off:
            self.init(text: "Clipboard stopped. \(Self.restart)", tone: .attention)
        case _ where status.files == .crashed || status.files == .off:
            self.init(text: "Files stopped. \(Self.restart)", tone: .attention)
        case _ where status.clipboard == .on:
            self.init(text: "Clipboard connected, files waiting", tone: .attention)
        default: self.init(text: "Files connected, clipboard waiting", tone: .attention)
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
