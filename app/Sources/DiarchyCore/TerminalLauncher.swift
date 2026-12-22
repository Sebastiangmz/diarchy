import Foundation

/// Opens a terminal window on the host: `diarchy-terminal` in Ghostty when it is installed, else in Terminal.
public struct TerminalLauncher: Sendable {
    private let paths: Paths
    private let runner: any CommandRunner
    private let ghostty: URL?

    public init(paths: Paths, runner: any CommandRunner, ghostty: URL?) {
        self.paths = paths
        self.runner = runner
        self.ghostty = ghostty
    }

    /// `nil` once the window was asked for, else what went wrong.
    public func open() async -> String? {
        let script = paths.localBin("diarchy-terminal")
        guard FileManager.default.isExecutableFile(atPath: script) else {
            return "diarchy-terminal is not installed. Open Settings and choose Install on This Mac."
        }
        // Ghostty takes its command only from a new instance; Terminal runs an executable it is asked to open.
        let arguments = ghostty.map { ["-na", $0.path, "--args", "-e", script] } ?? ["-a", "Terminal", script]
        do {
            let result = try await runner.run(
                executable: "/usr/bin/open", arguments: arguments, environment: nil, stdin: nil, timeout: 10)
            return result.succeeded ? nil : "Could not open a terminal: \(result.firstErrorLine)"
        } catch {
            return "Could not open a terminal: \(error)"
        }
    }
}
