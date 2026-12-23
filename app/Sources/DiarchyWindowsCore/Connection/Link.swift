/// The times of the connection, spec sections 5 and 6.
struct LinkTiming: Sendable {
    /// Until the greeting: ssh has to find a route and log in first.
    var connectLimit: Duration = .seconds(30)
    var requestLimit: Duration = .seconds(10)
    var controlPing: Duration = .seconds(3)
    var controlSilence: Duration = .seconds(12)
    var mediaPing: Duration = .seconds(2)
    /// While a key is down in a window of the Host.
    var keyPing: Duration = .milliseconds(300)
    var mediaSilence: Duration = .seconds(10)
    var firstRetry: Duration = .milliseconds(500)
    var lastRetry: Duration = .seconds(30)
    /// For a Host that needs an update: trying often would not help.
    var updateRetry: Duration = .seconds(60)
    /// How long the Host may take to give its windows back before the connection is cut.
    var goodbye: Duration = .seconds(4)
    /// A connection that lasted this long was good: the next failure is retried quickly again.
    var stable: Duration = .seconds(10)
}

/// The waits between attempts.
struct Backoff {
    private let first: Duration
    private let last: Duration
    private var wait: Duration

    init(first: Duration, last: Duration) {
        self.first = first
        self.last = last
        wait = first
    }

    mutating func next() -> Duration {
        defer { wait = min(wait * 2, last) }
        return wait
    }

    mutating func reset() { wait = first }
}

/// Why one attempt of a channel is over.
struct LinkEnd: Equatable, Sendable {
    enum Cause: Equatable, Sendable {
        /// This end closed it.
        case closed
        /// Given up before the greeting, to start another attempt at once.
        case abandoned
        case outdated
        /// The reason, for the user.
        case failed(String)
    }

    var greeted: Bool
    var cause: Cause

    /// The reason to show while the Host cannot be reached.
    var message: String? {
        switch cause {
        case .closed, .abandoned: nil
        case .outdated: "Update Diarchy on the host"
        case .failed(let reason): reason
        }
    }

    static let silent = Cause.failed("The host stopped answering.")
    static let unanswered = Cause.failed("The host did not answer. Check that it is on.")
    static let unreadable = Cause.failed("The host sent something unreadable. Update Diarchy on the host.")

    /// What an attempt that ended on its own says about itself.
    static func cause(of exit: ChildPipe.Exit) -> Cause {
        // The shell of the Host did not find `diarchy-windows`.
        if exit.status == 127 { return .outdated }
        return .failed(exit.lastErrorLine ?? "The connection to the host ended.")
    }
}
