/// Keeps the shared SSH connection from being dropped under an operation whose command it would cut: a stream start
/// or stop, an install, a pairing. Operations `hold` it (any number at once, also nested); `drop` waits until none
/// does.
public actor ConnectionGate {
    private var holders = 0
    private var dropping = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// Suspends only while a drop is running, never for one that is still waiting.
    public func hold() async {
        while dropping { await nextChange() }
        holders += 1
    }

    public func release() {
        holders -= 1
        if holders == 0 { resumeWaiters() }
    }

    public func holding<Value: Sendable>(_ operation: @Sendable () async -> Value) async -> Value {
        await hold()
        let value = await operation()
        release()
        return value
    }

    /// Runs `drop` once nothing holds the connection; a `hold` asked for meanwhile waits until it is done.
    public func drop(_ drop: @Sendable () async -> Void) async {
        while holders > 0 || dropping { await nextChange() }
        dropping = true
        await drop()
        dropping = false
        resumeWaiters()
    }

    /// `drop`, but only when it need not wait; `false` when something holds the connection and nothing was done.
    public func dropIfIdle(_ operation: @Sendable () async -> Void) async -> Bool {
        guard holders == 0, !dropping else { return false }
        await drop(operation)
        return true
    }

    /// Test hook: called each time a `hold` or a `drop` starts waiting.
    private var waitingObserver: (@Sendable () -> Void)?

    func observeWaiting(_ observer: @escaping @Sendable () -> Void) { waitingObserver = observer }

    private func nextChange() async {
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            waitingObserver?()
        }
    }

    private func resumeWaiters() {
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume() }
    }
}
