import Foundation

public enum Mode: Equatable, Sendable {
    case off
    case kvm
    case streaming
    case transitioning
}

public enum ModeTarget: Equatable, Sendable {
    case off
    case kvm
    case streaming
}

public struct ModeSnapshot: Equatable, Sendable {
    public var mode: Mode
    /// Text to show after `Error: `; never carries the prefix itself.
    public var error: String?
    /// What the host says is wrong with a stream that runs anyway.
    public var warning: String?

    public init(mode: Mode, error: String? = nil, warning: String? = nil) {
        self.mode = mode
        self.error = error
        self.warning = warning
    }
}

/// The off / KVM / streaming state machine (spec §8.6 and §11). It runs the transitions as commands and owns the
/// Moonlight child; it keeps no timers, and the only sleep is the injected TERM→KILL race. A stream that a sleep
/// broke is started again once (`systemWillSleep`, `systemDidWake`).
///
/// Transitions never overlap: while one runs the mode is `.transitioning` and `setMode`/`refresh` answer with the
/// current snapshot without running anything. Every transition is a chain of steps that each must succeed; on failure
/// the chain stops and its rollback runs.
public actor ModeController {
    private let paths: Paths
    private let runner: any CommandRunner
    private let agent: HostAgentClient
    private let sleep: @Sendable (Duration) async throws -> Void
    private let isExecutable: @Sendable (String) -> Bool
    private let now: @Sendable () -> ContinuousClock.Instant
    private let onChange: @Sendable (ModeSnapshot) -> Void
    private let windowActivator: any StreamWindowActivating
    private let screen: @Sendable () async -> ScreenFacts?
    private let decodesAV1: Bool
    private let sleepWhileAwake: @Sendable (Duration) async throws -> Void
    private let beforeStreamRestart: @Sendable () async -> Void
    private let suspendWindows: @Sendable () async -> Void
    private let resumeWindows: @Sendable () async -> Void
    /// `suspendWindows` ran and `resumeWindows` is due.
    private var windowsSuspended = false
    /// Held while a transition or a stream stop runs commands, so the shared connection is not dropped under them.
    private let connection: ConnectionGate

    private var mode: Mode = .off
    private var error: String?
    private var warning: String?
    /// The running Moonlight child, `nil` unless streaming.
    private var child: (any ChildProcess)?
    /// Identifies the child the exit watcher is waiting for; bumped once per started child. A watcher whose child was
    /// released finds `child == nil`, or (after a restart) a newer number, and does nothing.
    private var generation = 0
    /// Exit watchers that have not finished yet, by generation; each removes itself when done. Only a test hook reads it.
    private var watchers: [Int: Task<Void, Never>] = [:]
    private var newestWatcher = 0
    /// Bumped on every state change, so a `refresh` that was suspended across one can tell its result is stale.
    private var epoch = 0
    /// A `diarchy-host stream stop` failed and the host stream may still run. The next refresh, or choosing Off, retries it.
    private var pendingStop = false
    /// Callers of `waitUntilIdle` suspended until the running transition ends.
    private var idleWaiters: [CheckedContinuation<ModeSnapshot, Never>] = []
    /// When the Mac went to sleep with a stream; `nil` once the wake was announced. The clock counts while it sleeps.
    private var sleptAt: ContinuousClock.Instant?
    /// The session whose Moonlight exited during that sleep, until the wake says whether the sleep broke it.
    private var unexplainedExit: Int?
    /// Fired when the wake is announced, or when the stream that waits for it is no longer wanted.
    private var wakeNotice: OneShot?

    /// A stream the sleep broke, being brought back. The mode stays `.streaming` meanwhile, so Off can be chosen.
    private struct Restart {
        let id: Int
        /// The host `stream start` in flight: ending the stream waits for it, so that its `stream stop` comes after.
        var attempt: Task<HostAgentError?, Never>?
        /// Ends the pause between two attempts.
        var pause: OneShot?
        /// The time the host had to come back is over.
        var expired = false
    }

    /// `nil` when none is wanted: ending the stream drops it, and its task then changes nothing.
    private var restart: Restart?
    private var restarts = 0
    /// Only a test hook reads it.
    private var restartTask: Task<Void, Never>?

    /// Limit for every local command (spec §11); ssh commands carry the agent client's own limit.
    private static let localTimeout: TimeInterval = 20
    /// A Moonlight child that exits sooner than this after its spawn is reported as having died at once.
    private static let quickExit: Duration = .seconds(5)
    private static let quickExitMessage = "Streaming closed immediately. Run Diagnostics to see why."
    private static let streamingNotInstalled =
        "Streaming is not installed on this Mac (use \"Install Streaming\" in Settings)."
    /// Time between SIGTERM and SIGKILL for the Moonlight child.
    private static let terminateGrace: Duration = .seconds(5)
    /// Sunshine's `ping_timeout` (`host/sunshine.conf`): after a longer sleep the host has ended the session.
    private static let sessionTimeout: Duration = .seconds(10)
    /// How long the host has to come back after a wake, and the pause between two attempts, in time the Mac is awake.
    private static let restartLimit: Duration = .seconds(60)
    private static let restartPause: Duration = .seconds(2)
    /// How long a stream that exited during a sleep waits for the wake to be announced, in time the Mac is awake.
    private static let wakeNoticeLimit: Duration = .seconds(10)

    public init(
        paths: Paths, runner: any CommandRunner, agent: HostAgentClient,
        sleep: @escaping @Sendable (Duration) async throws -> Void = systemSleep,
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        onChange: @escaping @Sendable (ModeSnapshot) -> Void = { _ in },
        windowActivator: any StreamWindowActivating = NoWindowActivation(),
        screen: @escaping @Sendable () async -> ScreenFacts? = { nil },
        decodesAV1: Bool = false,
        sleepWhileAwake: @escaping @Sendable (Duration) async throws -> Void = awakeSleep,
        beforeStreamRestart: @escaping @Sendable () async -> Void = {},
        suspendWindows: @escaping @Sendable () async -> Void = {},
        resumeWindows: @escaping @Sendable () async -> Void = {},
        connection: ConnectionGate = ConnectionGate()
    ) {
        self.paths = paths
        self.runner = runner
        self.agent = agent
        self.sleep = sleep
        self.isExecutable = isExecutable
        self.now = now
        self.onChange = onChange
        self.windowActivator = windowActivator
        self.screen = screen
        self.decodesAV1 = decodesAV1
        self.sleepWhileAwake = sleepWhileAwake
        self.beforeStreamRestart = beforeStreamRestart
        self.suspendWindows = suspendWindows
        self.resumeWindows = resumeWindows
        self.connection = connection
    }

    public var snapshot: ModeSnapshot { ModeSnapshot(mode: mode, error: error, warning: warning) }

    /// Suspends while a transition runs and returns the settled snapshot (at once when none runs). Callers are
    /// resumed by the state change that ends the transition, so nothing polls.
    public func waitUntilIdle() async -> ModeSnapshot {
        guard mode == .transitioning else { return snapshot }
        return await withCheckedContinuation { (continuation: CheckedContinuation<ModeSnapshot, Never>) in
            idleWaiters.append(continuation)
            idleWaiterObserver?()
        }
    }

    /// Test hook: called each time a caller starts waiting in `waitUntilIdle`, so a test can tell the waiter is parked.
    var idleWaiterObserver: (@Sendable () -> Void)?

    func observeIdleWaiters(_ observer: @escaping @Sendable () -> Void) { idleWaiterObserver = observer }

    // MARK: Refresh

    /// Derives the mode: a stream (running, or waiting to be brought back after a sleep) stays streaming and no
    /// command runs; otherwise `diarchy-kvm status` decides. Its error replaces whatever error the previous action
    /// left.
    public func refresh() async -> ModeSnapshot {
        guard mode != .transitioning else { return snapshot }
        if mode == .streaming { return finish(Outcome(mode: .streaming, warning: warning)) }

        let startedAt = epoch
        let retriedStop = pendingStop ? await streamStopFailure() : nil
        var outcome: Outcome
        switch await runLocal("diarchy-kvm", ["status"]) {
        case .failure(let failure): outcome = Outcome(mode: .off, error: failure.message)
        case .success(let result): outcome = Self.derive(from: result)
        }
        if let retriedStop { outcome.error = retriedStop }
        // A transition (or another state change) ran while the command was in flight: its result is newer.
        guard epoch == startedAt else { return snapshot }
        return finish(outcome)
    }

    /// The first line is `Diarchy KVM: <enabled|disabled>`; the exit code is not consulted because `disabled`
    /// exits 1.
    private static func derive(from result: CommandResult) -> Outcome {
        let prefix = "Diarchy KVM:"
        let firstLine = result.stdout.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if firstLine.hasPrefix(prefix) {
            switch firstLine.dropFirst(prefix.count).split(whereSeparator: \.isWhitespace).first {
            case "enabled": return Outcome(mode: .kvm)
            case "disabled": return Outcome(mode: .off)
            // Only the script of an older install says this. Reading it as KVM keeps Off selectable.
            case "degraded":
                return Outcome(
                    mode: .kvm,
                    error: "KVM from older Mac components is not fully running. Choose Off, then Install on This Mac in "
                        + "Settings › Connection.")
            default: break
            }
        }
        return Outcome(mode: .off, error: "diarchy-kvm status: unrecognized output: \(result.firstErrorLine)")
    }

    // MARK: Transitions

    public func setMode(_ target: ModeTarget) async -> ModeSnapshot {
        let from = mode
        let retryStop = target == .off && pendingStop
        guard from != .transitioning, retryStop || !ModeAvailability.isNoOp(current: from, target: target) else {
            return snapshot
        }
        begin()
        await connection.hold()
        let outcome: Outcome
        switch target {
        case .off: outcome = await goOff(from: from)
        case .kvm: outcome = await goKVM(from: from)
        case .streaming: outcome = await goStreaming(from: from)
        }
        await connection.release()
        if outcome.mode != .streaming { await releaseWindows() }
        return finish(outcome)
    }

    private struct Outcome {
        var mode: Mode
        var error: String?
        var warning: String?
    }

    private func goOff(from: Mode) async -> Outcome {
        switch from {
        case .streaming: return await stopStreaming()
        case .kvm:
            if let failure = await runChecked("diarchy-kvm", ["off"]) { return Outcome(mode: from, error: failure) }
            return Outcome(mode: .off)
        case .off: return Outcome(mode: from, error: await streamStopFailure())
        case .transitioning: return Outcome(mode: from)
        }
    }

    private func goKVM(from: Mode) async -> Outcome {
        if from == .streaming {
            let stopped = await stopStreaming()
            if stopped.error != nil { return stopped }
        }
        return await enableKVM()
    }

    private func goStreaming(from: Mode) async -> Outcome {
        // Nothing on the Mac or the host is touched when the Mac side cannot run a stream anyway.
        guard isExecutable(paths.localBin("diarchy-stream")), isExecutable(paths.moonlightExecutable) else {
            return Outcome(mode: from, error: Self.streamingNotInstalled)
        }
        // The host's windows go home first: a stream and the canvas they live on never run together.
        windowsSuspended = true
        await suspendWindows()
        if case .kvm = from, let failure = await runChecked("diarchy-kvm", ["off"]) {
            return Outcome(mode: from, error: failure)
        }
        return await startStreaming()
    }

    /// The host's addresses changed and Lan Mouse has a new configuration: a running KVM restarts to read it. Waits
    /// for a transition that is running; does nothing when KVM is not on afterwards.
    @discardableResult
    public func restartKVM() async -> ModeSnapshot {
        while mode == .transitioning { _ = await waitUntilIdle() }
        guard mode == .kvm else { return snapshot }
        begin()
        await connection.hold()
        let outcome: Outcome
        if let failure = await runChecked("diarchy-kvm", ["off"]) {
            outcome = Outcome(mode: .kvm, error: failure)
        } else {
            outcome = await turnKVMOn()
        }
        await connection.release()
        return finish(outcome)
    }

    /// `diarchy-host kvm start`, then `turnKVMOn`.
    private func enableKVM() async -> Outcome {
        do throws(HostAgentError) {
            try await agent.kvmStart()
        } catch {
            return Outcome(mode: .off, error: error.userMessage)
        }
        return await turnKVMOn()
    }

    /// `diarchy-kvm on` → `diarchy-kvm status` (exit 0 only when enabled); a failing step runs `diarchy-kvm off` as
    /// the rollback.
    private func turnKVMOn() async -> Outcome {
        var failure = await runChecked("diarchy-kvm", ["on"])
        if failure == nil { failure = await runChecked("diarchy-kvm", ["status"]) }
        guard let failure else { return Outcome(mode: .kvm) }
        if let rollback = await runChecked("diarchy-kvm", ["off"]) {
            return Outcome(mode: .off, error: "\(failure) (diarchy-kvm off also failed: \(rollback))")
        }
        return Outcome(mode: .off, error: failure)
    }

    /// What both ends of a stream are asked for.
    private struct StreamRequest {
        var config: DiarchyConfig
        var profile: StreamDisplayProfile

        var options: StreamStartOptions {
            StreamStartOptions(
                output: config.streamOutput, mode: profile.mode, scale: profile.scale, audio: config.streamAudio)
        }
    }

    private func streamRequest() async -> StreamRequest {
        // An absent, unreadable or invalid file gives the defaults (`diarchy-stream` then reports the file itself).
        let config = (try? ConfigStore(url: paths.configURL).load()) ?? DiarchyConfig(sshUser: "")
        return StreamRequest(config: config, profile: StreamDisplayProfile(config: config, screen: await screen()))
    }

    /// `diarchy-host stream start` → spawn `diarchy-stream`; either failing stops the host stream again.
    private func startStreaming() async -> Outcome {
        let request = await streamRequest()
        let started: StreamStartResult
        do throws(HostAgentError) {
            started = try await agent.streamStart(request.options)
        } catch {
            _ = await streamStopFailure()  // best effort: the start error is the one that matters
            return Outcome(mode: .off, error: error.userMessage)
        }
        return await showStream(started, request)
    }

    /// The Mac end of the host stream that just started. Both ends get the same picture: the host as flags,
    /// `diarchy-stream` in its environment (which wins over the file).
    private func showStream(_ started: StreamStartResult, _ request: StreamRequest) async -> Outcome {
        var environment = ProcessInfo.processInfo.environment
        environment["DIARCHY_STREAM_RESOLUTION"] = request.profile.mode.resolution
        environment["DIARCHY_STREAM_FPS"] = String(request.profile.mode.fps)
        environment["DIARCHY_STREAM_CODEC"] =
            request.config.streamCodec.decided(hostCodecs: started.codecs, decodesAV1: decodesAV1).rawValue
        let process: any ChildProcess
        do {
            process = try runner.spawn(
                executable: paths.localBin("diarchy-stream"), arguments: [], environment: environment)
        } catch {
            var message = "Could not start diarchy-stream: \(Self.describe(error))"
            if let stopFailure = await streamStopFailure() {
                message += " (diarchy-host stream stop also failed: \(stopFailure))"
            }
            return Outcome(mode: .off, error: message)
        }

        child = process
        generation += 1
        let watching = generation
        newestWatcher = watching
        let now = self.now
        let spawnedAt = now()
        watchers[watching] = Task { [weak self] in
            let code = await process.waitForExit()
            let lifetime = spawnedAt.duration(to: now())
            await self?.moonlightExited(
                generation: watching, lifetime: lifetime, exitCode: code, errorLine: process.lastErrorLine)
            await self?.watcherFinished(watching)
        }
        windowActivator.bringToFront(pid: process.pid)
        return Outcome(mode: .streaming, warning: started.warning)
    }

    /// Drops a restart that is under way, then releases the child first so its exit is not mistaken for Moonlight
    /// quitting on its own, terminates it (TERM, the injected 5 s race, KILL) and stops the host stream.
    private func stopStreaming() async -> Outcome {
        windowActivator.cancel()
        sleptAt = nil
        unexplainedExit = nil
        wakeNotice?.fire()
        let abandoned = restart
        restart = nil
        abandoned?.pause?.fire()
        _ = await abandoned?.attempt?.value
        let process = child
        child = nil
        await process?.terminateThenKill(after: Self.terminateGrace, sleep: sleep)
        return Outcome(mode: .off, error: await streamStopFailure())
    }

    // MARK: Sleep and wake

    /// The Mac is about to sleep.
    public func systemWillSleep() {
        if mode == .streaming { sleptAt = now() }
    }

    /// After a sleep longer than the session survives, the stream that ran is replaced. Moonlight does not say that
    /// it lost it: it waits behind an error dialog, and exits with 0 once that is closed. After a shorter sleep the
    /// session lives and nothing is done.
    public func systemDidWake() {
        let slept = sleptAt.map { $0.duration(to: now()) } ?? .zero
        sleptAt = nil
        if slept > Self.sessionTimeout, mode == .streaming {
            unexplainedExit = nil
            startRestart()
        }
        wakeNotice?.fire()
    }

    private func startRestart() {
        guard restart == nil else { return }  // one that is still trying goes on
        restarts += 1
        let id = restarts
        restart = Restart(id: id)
        let broken = child
        child = nil
        windowActivator.cancel()
        restartTask = Task { await bringBack(id, replacing: broken) }
    }

    /// Ends the session the sleep broke and starts another once the connection is repaired, asking again while the
    /// host is not back, for `restartLimit` at most.
    private func bringBack(_ id: Int, replacing broken: (any ChildProcess)?) async {
        let wait = sleepWhileAwake
        let limit = Task {
            try? await wait(Self.restartLimit)
            if !Task.isCancelled { restartExpired(id) }
        }
        defer { limit.cancel() }
        await broken?.terminateThenKill(after: Self.terminateGrace, sleep: sleep)
        await beforeStreamRestart()
        var failure: HostAgentError?
        while restart?.id == id {
            let attempt = Task { await attemptRestart(id) }
            restart?.attempt = attempt
            failure = await attempt.value
            guard restart?.id == id, let failure, Self.isHostAway(failure), restart?.expired == false else { break }
            await pauseRestart()
            if restart?.expired == true { break }
        }
        guard restart?.id == id, let failure else { return }
        restart = nil
        begin()
        _ = await streamStopFailure()  // the old session or a start that timed out may still run
        let reason =
            Self.isHostAway(failure)
            ? "The stream was not brought back: the host did not answer within 60 seconds after the Mac woke. "
            : "The stream was not brought back after the sleep: "
        await releaseWindows()
        finish(Outcome(mode: .off, error: reason + failure.userMessage))
    }

    /// One `stream start` of restart `id`; returns why the host did not start it. A restart that was dropped while
    /// the host answered changes nothing: whoever dropped it stops the host stream.
    private func attemptRestart(_ id: Int) async -> HostAgentError? {
        await connection.hold()
        var failure: HostAgentError?
        let request = await streamRequest()
        do throws(HostAgentError) {
            let started = try await agent.streamStart(request.options)
            if restart?.id == id {
                let outcome = await showStream(started, request)
                if restart?.id == id {
                    restart = nil
                    finish(outcome)
                    if outcome.mode != .streaming { await releaseWindows() }
                }
            }
        } catch {
            failure = error
        }
        await connection.release()
        return failure
    }

    private func pauseRestart() async {
        let pause = OneShot()
        restart?.pause = pause
        let wait = sleepWhileAwake
        let timer = Task {
            try? await wait(Self.restartPause)
            pause.fire()
        }
        await pause.wait()
        timer.cancel()
    }

    private func restartExpired(_ id: Int) {
        guard restart?.id == id else { return }
        restart?.expired = true
        restart?.pause?.fire()
    }

    private static func isHostAway(_ error: HostAgentError) -> Bool {
        switch error {
        case .transport, .timedOut: true
        case .agent, .malformedOutput, .unsupportedSchema, .invalidArgument: false
        }
    }

    private func waitForWakeNotice() async {
        let notice = OneShot()
        wakeNotice = notice
        let sleep = sleepWhileAwake
        let limit = Task {
            try? await sleep(Self.wakeNoticeLimit)
            notice.fire()
        }
        await notice.wait()
        limit.cancel()
    }

    /// Moonlight quit by itself: stop the host stream and go off. Ignored when the child was released meanwhile.
    /// A child that lived shorter than `quickExit` is reported: it most likely failed to start, and its output is lost.
    private func moonlightExited(
        generation exited: Int, lifetime: Duration, exitCode: Int32, errorLine: String?
    ) async {
        guard exited == generation, child != nil else { return }
        child = nil
        windowActivator.cancel()
        if sleptAt != nil {
            // Seen between the sleep and the announcement of the wake, which says whether the sleep broke the session.
            unexplainedExit = exited
            await waitForWakeNotice()
            guard unexplainedExit == exited else { return }  // replaced or stopped meanwhile
            unexplainedExit = nil
            sleptAt = nil
        }
        begin()
        var message = lifetime < Self.quickExit ? Self.quickExitMessage : nil
        if exitCode != 0 {
            let detail = "diarchy-stream exited with code \(exitCode)" + (errorLine.map { ": \($0)" } ?? "")
            message = message.map { "\($0) (\(detail))" } ?? detail
        }
        if let stopFailure = await streamStopFailure() {
            message = message.map { "\($0) (diarchy-host stream stop also failed: \(stopFailure))" } ?? stopFailure
        }
        await releaseWindows()
        finish(Outcome(mode: .off, error: message))
    }

    /// Nothing streams any more: the windows that gave way may come back.
    private func releaseWindows() async {
        guard windowsSuspended else { return }
        windowsSuspended = false
        await resumeWindows()
    }

    private func watcherFinished(_ generation: Int) { watchers[generation] = nil }

    /// Resolves once the exit watcher of session `generation` (default: the most recent one) has finished, whether it
    /// acted or was ignored. Generations count from 1 in the order the Moonlight children were started.
    func exitWatcherFinished(generation: Int? = nil) async {
        await watchers[generation ?? newestWatcher]?.value
    }

    /// Resolves once the restart of the last wake has ended: at once when that wake started none.
    func restartFinished() async { await restartTask?.value }

    // MARK: Commands

    private struct Failure: Error {
        var message: String
    }

    private func runLocal(_ name: String, _ arguments: [String]) async -> Result<CommandResult, Failure> {
        do {
            return .success(
                try await runner.run(
                    executable: paths.localBin(name), arguments: arguments, environment: nil, stdin: nil,
                    timeout: Self.localTimeout))
        } catch {
            return .failure(Failure(message: Self.describe(error)))
        }
    }

    /// `nil` on exit 0, else the message to show.
    private func runChecked(_ name: String, _ arguments: [String]) async -> String? {
        switch await runLocal(name, arguments) {
        case .failure(let failure): failure.message
        case .success(let result): result.succeeded ? nil : result.firstErrorLine
        }
    }

    /// `nil` when `diarchy-host stream stop` succeeded, else the message to show. A failure leaves a pending stop
    /// that a later refresh (or choosing Off) retries; a success clears it.
    private func streamStopFailure() async -> String? {
        await connection.hold()
        let failure: String?
        do throws(HostAgentError) {
            try await agent.streamStop()
            failure = nil
        } catch {
            failure = error.userMessage
        }
        await connection.release()
        pendingStop = failure != nil
        return failure
    }

    /// Launch cleanup: SIGTERM to a `diarchy-stream` or Moonlight that an earlier run of the app left behind (this
    /// controller owns no child yet), then a host `stream stop` when anything was found. Does nothing while
    /// streaming or transitioning, so it can never stop a live stream.
    public func stopOrphanedStream() async {
        guard mode == .off, child == nil else { return }
        var found = false
        for path in [paths.localBin("diarchy-stream"), paths.moonlightExecutable] {
            let pattern = "^(/bin/bash |/bin/sh |/usr/bin/env )?" + NSRegularExpression.escapedPattern(for: path)
            let result = try? await runner.run(
                executable: "/usr/bin/pkill", arguments: ["-TERM", "-f", pattern], environment: nil, stdin: nil,
                timeout: Self.localTimeout)
            if result?.exitCode == 0 { found = true }
        }
        if found { pendingStop = true }
    }

    /// Quit-timeout fallback: starts `diarchy-ssh -- … diarchy-host stream stop` in its own process group and does
    /// not wait for it, so the host stream stops even when the app exits first.
    public func spawnDetachedStreamStop() {
        agent.spawnDetachedStreamStop()
    }

    private static func describe(_ error: any Error) -> String {
        switch error {
        case let error as CommandError:
            switch error {
            case .launchFailed(_, let message): message
            case .timedOut(let command): "\(command) did not respond in time"
            }
        case is CancellationError: "cancelled"
        default: String(describing: error)
        }
    }

    // MARK: State

    private func begin() {
        epoch += 1
        mode = .transitioning
        error = nil
        onChange(snapshot)
    }

    @discardableResult
    private func finish(_ outcome: Outcome) -> ModeSnapshot {
        epoch += 1
        mode = outcome.mode
        error = outcome.error
        warning = outcome.warning
        onChange(snapshot)
        let settled = snapshot
        let waiting = idleWaiters
        idleWaiters = []
        for waiter in waiting { waiter.resume(returning: settled) }
        return settled
    }
}
