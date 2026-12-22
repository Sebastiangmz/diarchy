import Foundation

@testable import DiarchyCore

/// A `FakeCommandRunner` whose chosen calls stay in flight until the test lets them go, to order concurrent work
/// without sleeping. `run` calls are labelled `name arguments…`.
final class GatedRunner: CommandRunner, @unchecked Sendable {  // every access holds `lock`
    final class Gate: @unchecked Sendable {  // OneShot guards its own state
        let arrived = OneShot()
        let released = OneShot()
    }

    let fake = FakeCommandRunner()
    private let lock = NSLock()
    private var gates: [String: Gate] = [:]

    var labels: [String] { fake.calls.map(Self.label) }

    /// The next call with this label parks; later ones pass.
    func gate(_ label: String) -> Gate {
        let gate = Gate()
        lock.withLock { gates[label] = gate }
        return gate
    }

    static func label(_ call: FakeCommandRunner.Call) -> String {
        ([(call.executable as NSString).lastPathComponent] + call.arguments).joined(separator: " ")
    }

    func run(
        executable: String, arguments: [String], environment: [String: String]?, stdin: Data?,
        timeout: TimeInterval
    ) async throws -> CommandResult {
        let label = ([(executable as NSString).lastPathComponent] + arguments).joined(separator: " ")
        let gate = lock.withLock { gates.removeValue(forKey: label) }
        let result: Result<CommandResult, any Error>
        do {
            result = .success(
                try await fake.run(
                    executable: executable, arguments: arguments, environment: environment, stdin: stdin,
                    timeout: timeout))
        } catch {
            result = .failure(error)
        }
        if let gate {
            gate.arrived.fire()
            await gate.released.wait()
        }
        return try result.get()
    }

    func runStreaming(
        executable: String, arguments: [String], environment: [String: String]?, stdin: Data?,
        timeout: TimeInterval, onLine: @escaping @Sendable (String) -> Void
    ) async throws -> CommandResult {
        try await fake.runStreaming(
            executable: executable, arguments: arguments, environment: environment, stdin: stdin, timeout: timeout,
            onLine: onLine)
    }

    func spawn(executable: String, arguments: [String], environment: [String: String]?) throws -> any ChildProcess {
        try fake.spawn(executable: executable, arguments: arguments, environment: environment)
    }
}
