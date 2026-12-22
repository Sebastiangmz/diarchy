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
/// shared connection is dropped, after a Mac event or for new addresses, only once no operation holds it.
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
    /// The shared connection is to be dropped, and the link reconnected after that.
    private var resetDue = false
    private var relinkDue = false
    /// The drop that waits for the connection to be free.
    private var waitingReset: Task<Void, Never>?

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
        while let task = work ?? waitingReset { await task.value }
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
        // The link has its own ssh processes: it need not wait for the shared connection.
        _ = await run("diarchy-link", ["reconnect"])
        await reset(relink: false)
        onRecovery(await learn())
    }

    /// `diarchy-lan-learn`; when the addresses changed, renders the Lan Mouse configuration and moves the link to
    /// them.
    private func learn() async -> ConnectionRecovery {
        var changed = false
        await connection.hold()
        let learned = await run("diarchy-lan-learn", timeout: Self.learnTimeout)
        await connection.release()
        if let learned, learned.succeeded {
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
        // The link may run over Tailscale, and the menu's own polling would keep the shared connection there.
        if changed { await reset(relink: true) }
        return recovery
    }

    /// Drops the shared connection, so that the next command makes a new one, and with `relink` moves the link to it.
    /// At once when nothing holds the connection; else as soon as it is free, without holding back repairs.
    private func reset(relink: Bool) async {
        resetDue = true
        if relink { relinkDue = true }
        guard waitingReset == nil else { return }
        if await connection.dropIfIdle({ await self.dropSharedConnection() }) {
            await relinkIfDue()
        } else {
            waitingReset = Task {
                while resetDue {
                    await connection.drop { await self.dropSharedConnection() }
                    await relinkIfDue()
                }
                waitingReset = nil
            }
        }
    }

    private func dropSharedConnection() async {
        resetDue = false  // every change known until now is served by this drop
        _ = await run("diarchy-ssh", ["--reset"])
    }

    private func relinkIfDue() async {
        guard relinkDue else { return }
        relinkDue = false
        _ = await run("diarchy-link", ["reconnect"])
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
