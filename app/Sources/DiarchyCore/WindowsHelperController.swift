import Foundation

/// What a running helper is told about the app.
public struct WindowsHelperSettings: Equatable, Sendable {
    public var hostSide: KVMSide
    public var kvm: Bool
    public var windows: Bool
    /// Files belong to the link and are on with it.
    public var files: Bool

    public init(hostSide: KVMSide, kvm: Bool, windows: Bool, files: Bool) {
        self.hostSide = hostSide
        self.kvm = kvm
        self.windows = windows
        self.files = files
    }

    var command: WindowsHelperCommand {
        .settings(hostSide: hostSide.rawValue, kvm: kvm, windows: windows, files: files)
    }

    /// `nil` when the helper must not run: both its jobs are switched off, or the setup does not reach a confirmed host
    /// key yet (the first three steps of the checklist). Whether the host answers is the helper's own business.
    public init?(config: DiarchyConfig?, checklist: ChecklistResult?, mode: Mode) {
        let needed: Set<StepID> = [.components, .configuration, .hostKey]
        guard let config, config.windowsEnabled || config.linkEnabled, let checklist,
            checklist.steps.allSatisfy({ !needed.contains($0.id) || $0.state == .ok })
        else { return nil }
        self.init(
            hostSide: config.kvmSide, kvm: mode == .kvm, windows: config.windowsEnabled, files: config.linkEnabled)
    }
}

/// What is known of the helper while it is wanted.
public struct WindowsHelperSnapshot: Equatable, Sendable {
    /// The last word of the running helper; `nil` while it has said nothing yet.
    public var status: WindowsHelperStatus?
    /// It ended by itself, or could not start, and is started again after a pause.
    public var stopped: Bool

    public init(status: WindowsHelperStatus?, stopped: Bool) {
        self.status = status
        self.stopped = stopped
    }
}

/// Starts, watches, restarts and ends Diarchy Windows.app (windows and files), and talks to it over its pipes.
public actor WindowsHelperController {
    private let launch: HelperLauncher
    private let onChange: @Sendable (WindowsHelperSnapshot?) -> Void
    private let onNotice: @Sendable (WindowsHelperNotice.Text) -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> ContinuousClock.Instant

    /// `nil` when the helper is not wanted.
    private var settings: WindowsHelperSettings?
    /// Set between `suspend` and `resume`; a helper started meanwhile is suspended too.
    private var suspendReason: String?
    private var process: (any HelperProcess)?
    private var status: WindowsHelperStatus?
    /// Bumped with each start and end, so that a helper that was replaced is not listened to.
    private var generation = 0
    private var startedAt: ContinuousClock.Instant?
    private var pause = WindowsHelperController.firstPause
    /// The next start, while one is waiting for its pause.
    private var retry: Task<Void, Never>?
    /// Fired when the running helper has handed the windows back, or ended.
    private var suspended: OneShot?

    private static let firstPause: Duration = .seconds(1)
    private static let longestPause: Duration = .seconds(60)
    /// A helper that ran this long before it ended did not fail to start: the pauses begin again.
    private static let stableRun: Duration = .seconds(60)
    private static let suspendLimit: Duration = .seconds(5)
    /// The helper takes 3 s at most to give the windows back once its input ends.
    private static let endLimit: Duration = .seconds(5)
    private static let killGrace: Duration = .seconds(2)

    public init(
        launch: @escaping HelperLauncher,
        onChange: @escaping @Sendable (WindowsHelperSnapshot?) -> Void = { _ in },
        onNotice: @escaping @Sendable (WindowsHelperNotice.Text) -> Void = { _ in },
        sleep: @escaping @Sendable (Duration) async throws -> Void = systemSleep,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.launch = launch
        self.onChange = onChange
        self.onNotice = onNotice
        self.sleep = sleep
        self.now = now
    }

    public var snapshot: WindowsHelperSnapshot? {
        settings.map { _ in WindowsHelperSnapshot(status: status, stopped: retry != nil) }
    }

    /// Runs the helper with these settings, or ends it with `nil`.
    public func configure(_ wanted: WindowsHelperSettings?) async {
        guard wanted != settings else { return }
        settings = wanted
        guard let wanted else {
            pause = Self.firstPause
            await stop()
            return
        }
        if process != nil {
            send(wanted.command)
        } else if retry == nil {
            start()
        }
    }

    /// Replaces the helper: its connections go to a host or run programs that are not the current ones.
    public func restart() async {
        guard settings != nil else { return }
        pause = Self.firstPause
        await stop()
        if process == nil, retry == nil { start() }
    }

    /// Does nothing while no helper runs.
    public func send(_ command: WindowsHelperCommand) {
        guard let process, var line = try? JSONEncoder().encode(command) else { return }
        line.append(0x0A)
        process.send(line)
    }

    /// Returns once the host has its windows back, or after 5 s.
    public func suspend(reason: String) async {
        suspendReason = reason
        guard process != nil, status?.state != .suspended else { return }
        // Without window passing there is nothing to give back, and the helper never says `suspended`. It is told
        // all the same, for when windows are switched on while the stream runs.
        guard status?.state != .off else { return send(.suspend(reason: reason)) }
        let done = OneShot()
        suspended = done
        send(.suspend(reason: reason))
        let sleep = sleep
        let limit = Task {
            try? await sleep(Self.suspendLimit)
            done.fire()
        }
        await done.wait()
        limit.cancel()
    }

    public func resume() {
        guard suspendReason != nil else { return }
        suspendReason = nil
        // Until the helper says more: the next `suspend` must not take the old state for its answer.
        if status?.state == .suspended {
            status?.state = .connecting
            status?.message = ""
            publish()
        }
        send(.resume)
    }

    private func start() {
        guard let settings else { return }
        generation += 1
        let current = generation
        let (lines, continuation) = AsyncStream.makeStream(of: String.self)
        let started: any HelperProcess
        do {
            started = try launch { continuation.yield($0) }
        } catch {
            continuation.finish()
            startLater()
            return
        }
        process = started
        startedAt = now()
        send(settings.command)
        if let suspendReason { send(.suspend(reason: suspendReason)) }
        publish()
        Task {
            for await line in lines { read(line, from: current) }
        }
        Task {
            _ = await started.waitForExit()
            continuation.finish()
            ended(current)
        }
    }

    private func read(_ line: String, from helper: Int) {
        let data = Data(line.utf8)
        // Also from a helper that is being ended: what it has to tell the user still happened.
        if let said = try? JSONDecoder().decode(WindowsHelperNotice.self, from: data) { return onNotice(said.notice) }
        guard helper == generation, let said = try? JSONDecoder().decode(WindowsHelperStatus.self, from: data)
        else { return }
        status = said
        if said.state == .suspended || said.state == .off { suspended?.fire() }
        publish()
    }

    /// The helper ended without being asked to.
    private func ended(_ helper: Int) {
        guard helper == generation else { return }
        process = nil
        status = nil
        suspended?.fire()
        if let startedAt, startedAt.duration(to: now()) >= Self.stableRun { pause = Self.firstPause }
        startLater()
    }

    private func startLater() {
        let wait = pause
        let sleep = sleep
        pause = min(pause * 2, Self.longestPause)
        retry = Task {
            try? await sleep(wait)
            guard !Task.isCancelled else { return }
            retry = nil
            start()
        }
        publish()
    }

    /// Ends the running helper, leaving it the time to hand the windows back.
    private func stop() async {
        retry?.cancel()
        retry = nil
        generation += 1
        let running = process
        process = nil
        status = nil
        suspended?.fire()
        publish()
        guard let running else { return }
        running.closeInput()
        let gone = OneShot()
        let exit = Task {
            _ = await running.waitForExit()
            gone.fire()
        }
        let sleep = sleep
        let limit = Task {
            try? await sleep(Self.endLimit)
            gone.fire()
        }
        await gone.wait()
        limit.cancel()
        await running.terminateThenKill(after: Self.killGrace, sleep: sleep)
        await exit.value
    }

    private func publish() { onChange(snapshot) }
}
