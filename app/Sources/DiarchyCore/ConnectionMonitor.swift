import Foundation

/// What one repair of the connection found.
public struct ConnectionRecovery: Equatable, Sendable {
    /// The host has new LAN addresses and the Lan Mouse configuration now holds them: a running KVM must restart.
    public var addressesChanged: Bool
    /// A local step that should have worked failed; a host that is away is not one.
    public var error: String?

    public init(addressesChanged: Bool, error: String? = nil) {
        self.addressesChanged = addressesChanged
        self.error = error
    }
}

/// Repairs the connection after this Mac woke or changed networks: drops the shared SSH connection, reconnects the
/// link and learns the host's addresses again. Events are collected until two quiet seconds pass, and only one
/// repair runs at a time; events that arrive meanwhile run it once more.
public actor ConnectionMonitor {
    private let paths: Paths
    private let runner: any CommandRunner
    private let isExecutable: @Sendable (String) -> Bool
    private let sleep: @Sendable (Duration) async throws -> Void
    private let onRecovery: @Sendable (ConnectionRecovery) -> Void

    private var events = 0
    private var work: Task<Void, Never>?
    private var networkPath: String?

    private static let quiet: Duration = .seconds(2)
    private static let localTimeout: TimeInterval = 20
    /// `diarchy-lan-learn` asks the host over SSH.
    private static let learnTimeout: TimeInterval = 30

    public init(
        paths: Paths, runner: any CommandRunner,
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        sleep: @escaping @Sendable (Duration) async throws -> Void = systemSleep,
        onRecovery: @escaping @Sendable (ConnectionRecovery) -> Void = { _ in }
    ) {
        self.paths = paths
        self.runner = runner
        self.isExecutable = isExecutable
        self.sleep = sleep
        self.onRecovery = onRecovery
    }

    public func didWake() { schedule() }

    /// `signature` describes the current network path. The first one is the path at launch; after that only a
    /// different one counts.
    public func networkPathChanged(_ signature: String) {
        guard signature != networkPath else { return }
        let atLaunch = networkPath == nil
        networkPath = signature
        if !atLaunch { schedule() }
    }

    /// Returns once no repair is pending or running.
    public func settled() async { await work?.value }

    private func schedule() {
        events += 1
        if work == nil { work = Task { await drain() } }
    }

    private func drain() async {
        var handled = 0
        while handled != events {
            repeat {
                handled = events
                try? await sleep(Self.quiet)
            } while handled != events
            await repair()
        }
        work = nil
    }

    private func repair() async {
        _ = await run("diarchy-ssh", ["--reset"])
        _ = await run("diarchy-link", ["reconnect"])
        var recovery = ConnectionRecovery(addressesChanged: false)
        if let learned = await run("diarchy-lan-learn", timeout: Self.learnTimeout), learned.succeeded,
            learned.stdout.split(whereSeparator: \.isNewline).contains("changed=1")
        {
            if let rendered = await run("diarchy-kvm-configure") {
                recovery.addressesChanged = rendered.succeeded
                if !rendered.succeeded { recovery.error = rendered.firstErrorLine }
            }
        }
        onRecovery(recovery)
    }

    /// `nil` when the script is not installed or could not run to its end.
    private func run(
        _ name: String, _ arguments: [String] = [], timeout: TimeInterval = ConnectionMonitor.localTimeout
    ) async -> CommandResult? {
        guard isExecutable(paths.localBin(name)) else { return nil }
        return try? await runner.run(
            executable: paths.localBin(name), arguments: arguments, environment: nil, stdin: nil, timeout: timeout)
    }
}
