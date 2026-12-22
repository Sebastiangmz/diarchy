import Foundation

/// What one repair of the connection, or one learning of the host's addresses, found.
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

/// Keeps the connection to the host usable.
///
/// After this Mac woke or changed networks it repairs it: drops the shared SSH connection, reconnects the link and
/// learns the host's addresses again. Events are collected until two quiet seconds pass.
///
/// The host can also get a new address with no event on this Mac, so `refreshAddresses` learns them on its own.
///
/// Only one repair or learning runs at a time; events that arrive meanwhile run the repair afterwards. New addresses
/// are rendered into the Lan Mouse configuration; a rendering that fails is tried again at the next learning. The
/// shared connection is dropped and the link reconnected to them once no operation holds the connection.
public actor ConnectionMonitor {
    private let paths: Paths
    private let runner: any CommandRunner
    private let isExecutable: @Sendable (String) -> Bool
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let onRecovery: @Sendable (ConnectionRecovery) -> Void
    private let connection: ConnectionGate

    private var events = 0
    /// The events the newest repair covers.
    private var handled = 0
    private var work: Task<Void, Never>?
    private var networkPath: String?
    /// When the addresses were last learned successfully.
    private var learnedAt: ContinuousClock.Instant?
    /// The Lan Mouse configuration does not hold the newest addresses yet.
    private var renderDue = false
    /// The shared connection and the link still use the previous addresses.
    private var relinkDue = false
    private var relinking: Task<Void, Never>?

    private static let quiet: Duration = .seconds(2)
    private static let localTimeout: TimeInterval = 20
    /// `diarchy-lan-learn` asks the host over SSH.
    private static let learnTimeout: TimeInterval = 30
    /// Older addresses than this are learned again by `refreshAddresses`.
    private static let freshness: Duration = .seconds(600)

    public init(
        paths: Paths, runner: any CommandRunner,
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        sleep: @escaping @Sendable (Duration) async throws -> Void = systemSleep,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        onRecovery: @escaping @Sendable (ConnectionRecovery) -> Void = { _ in },
        connection: ConnectionGate = ConnectionGate()
    ) {
        self.paths = paths
        self.runner = runner
        self.isExecutable = isExecutable
        self.sleep = sleep
        self.now = now
        self.onRecovery = onRecovery
        self.connection = connection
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

    /// Learns the host's addresses unless they are fresh or something is already running. A host that is away is not
    /// reported, and the next call tries again.
    public func refreshAddresses() {
        if let learnedAt, learnedAt.duration(to: now()) <= Self.freshness { return }
        guard work == nil else { return }
        work = Task {
            let recovery = await learn()
            if recovery != ConnectionRecovery(addressesChanged: false) { onRecovery(recovery) }
            await drain()
        }
    }

    /// Returns once no repair, learning or reconnect is pending or running.
    public func settled() async {
        while let task = work ?? relinking { await task.value }
    }

    private func schedule() {
        events += 1
        if work == nil { work = Task { await drain() } }
    }

    private func drain() async {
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
        onRecovery(await learn())
    }

    /// `diarchy-lan-learn`; when the addresses changed, renders the Lan Mouse configuration and moves the link to
    /// them.
    private func learn() async -> ConnectionRecovery {
        var changed = false
        if let learned = await run("diarchy-lan-learn", timeout: Self.learnTimeout), learned.succeeded {
            learnedAt = now()
            changed = learned.stdout.split(whereSeparator: \.isNewline).contains("changed=1")
        }
        if changed { renderDue = true }
        var recovery = ConnectionRecovery(addressesChanged: false)
        if renderDue, let rendered = await run("diarchy-kvm-configure") {
            renderDue = !rendered.succeeded
            recovery.addressesChanged = rendered.succeeded
            if !rendered.succeeded { recovery.error = rendered.firstErrorLine }
        }
        if changed { relinkWhenIdle() }
        return recovery
    }

    /// The shared connection and the link may run over Tailscale, and the menu's own polling would keep them there:
    /// new ones take the LAN. Not under a running operation, and without holding back repairs while it waits.
    private func relinkWhenIdle() {
        relinkDue = true
        guard relinking == nil else { return }
        relinking = Task {
            while relinkDue {
                await connection.drop { await self.dropSharedConnection() }
                _ = await run("diarchy-link", ["reconnect"])
            }
            relinking = nil
        }
    }

    private func dropSharedConnection() async {
        relinkDue = false  // every change learned until now is served by this drop
        _ = await run("diarchy-ssh", ["--reset"])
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
