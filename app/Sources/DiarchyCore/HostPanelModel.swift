import Foundation
import Observation

/// What the menu's host panel shows. It asks the host only while the menu is visible, every `interval` after the
/// previous answer, and never twice at once.
@MainActor @Observable
public final class HostPanelModel {
    public enum State: Equatable, Sendable {
        case loading
        case data(HostMetrics)
        /// The last answer, `age` old. `reason` says why there is no newer one; `nil` while one is being asked for.
        case stale(HostMetrics, age: Duration, reason: String?)
        case offline(reason: String)

        /// Short remark for the panel's heading.
        public var note: String? {
            switch self {
            case .loading: "Loading…"
            case .data, .offline: nil
            case .stale(_, let age, _):
                switch age.components.seconds {
                case ..<60: "\(age.components.seconds) s old"
                case ..<3600: "\(age.components.seconds / 60) min old"
                default: "\(age.components.seconds / 3600) h old"
                }
            }
        }
    }

    public nonisolated static let interval: Duration = .seconds(3)

    public private(set) var state = State.loading

    @ObservationIgnored private let fetch: @Sendable () async throws -> HostMetrics
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var visible = false
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var pause: Task<Void, Never>?
    @ObservationIgnored private var last: (metrics: HostMetrics, at: ContinuousClock.Instant)?

    public init(
        fetch: @escaping @Sendable () async throws -> HostMetrics,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = systemSleep
    ) {
        self.fetch = fetch
        self.now = now
        self.sleep = sleep
    }

    /// Call whenever the menu opens or closes. A call that is under way when it closes is left to finish.
    /// Returns the polling task, which ends on its own once the menu is closed.
    @discardableResult
    public func setVisible(_ visible: Bool) -> Task<Void, Never>? {
        self.visible = visible
        guard visible else {
            pause?.cancel()
            return loop
        }
        // Data from an earlier visit must not pass for current while the first answer is on its way.
        if let last, now() - last.at > Self.interval * 2 {
            state = .stale(last.metrics, age: now() - last.at, reason: nil)
        }
        if loop == nil { loop = Task { await poll() } }
        return loop
    }

    private func poll() async {
        while visible {
            await refresh()
            guard visible else { break }
            let pause = Task { [sleep] in _ = try? await sleep(Self.interval) }
            self.pause = pause
            await pause.value
        }
        loop = nil
    }

    private func refresh() async {
        do {
            let metrics = try await fetch()
            last = (metrics, now())
            state = .data(metrics)
        } catch {
            let reason = Self.reason(for: error)
            if let last {
                state = .stale(last.metrics, age: now() - last.at, reason: reason)
            } else {
                state = .offline(reason: reason)
            }
        }
    }

    private static func reason(for error: any Error) -> String {
        let check = "Check that the host is on and connected."
        let install = "Open Settings and choose Install on the Host."
        guard let error = error as? HostAgentError else { return String(describing: error) }
        switch error {
        case .transport(let message):
            var text = message
            for prefix in ["diarchy-ssh: ", "diarchy-route: "] where text.hasPrefix(prefix) {
                text.removeFirst(prefix.count)
            }
            text = text.prefix(1).uppercased() + text.dropFirst()
            if !text.hasSuffix(".") { text += "." }
            let away = ["unreachable", "timed out", "did not respond"].contains { text.contains($0) }
            return away ? "\(text) \(check)" : text
        case .timedOut:
            return "The host did not answer in time. \(check)"
        case .agent(.usage, _):
            return "The host agent is older than this app. \(install)"
        case .malformedOutput, .unsupportedSchema:
            return "\(error.userMessage). \(install)"
        case .agent, .invalidArgument:
            return error.userMessage
        }
    }
}
