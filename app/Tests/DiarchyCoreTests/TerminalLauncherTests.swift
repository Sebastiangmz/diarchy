import Foundation
import Testing
@testable import DiarchyCore

@Suite struct TerminalLauncherTests {
    private static let ghostty = URL(fileURLWithPath: "/Applications/Ghostty.app", isDirectory: true)

    /// A home with `diarchy-terminal` installed.
    private static func installedHome(_ root: URL) throws -> Paths {
        let paths = Paths(home: root, payload: nil)
        let script = URL(fileURLWithPath: paths.localBin("diarchy-terminal"))
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return paths
    }

    private static func runner(exit: Int32 = 0, stderr: String = "") -> FakeCommandRunner {
        let runner = FakeCommandRunner()
        runner.when({ _ in true }, return: .success(CommandResult(exitCode: exit, stderr: stderr)))
        return runner
    }

    @Test func opensGhosttyWhenItIsInstalled() async throws {
        try await withTempDirAsync { root in
            let paths = try Self.installedHome(root)
            let runner = Self.runner()
            let failure = await TerminalLauncher(paths: paths, runner: runner, ghostty: Self.ghostty).open()
            #expect(failure == nil)
            #expect(runner.calls.map(\.commandLine) == [
                "/usr/bin/open -na /Applications/Ghostty.app --args -e \(paths.localBin("diarchy-terminal"))"
            ])
        }
    }

    @Test func opensTerminalWithoutGhostty() async throws {
        try await withTempDirAsync { root in
            let paths = try Self.installedHome(root)
            let runner = Self.runner()
            #expect(await TerminalLauncher(paths: paths, runner: runner, ghostty: nil).open() == nil)
            #expect(runner.calls.map(\.commandLine) == [
                "/usr/bin/open -a Terminal \(paths.localBin("diarchy-terminal"))"
            ])
        }
    }

    @Test func aMacWithoutTheScriptIsToldToInstall() async throws {
        try await withTempDirAsync { root in
            let runner = Self.runner()
            let paths = Paths(home: root, payload: nil)
            let failure = await TerminalLauncher(paths: paths, runner: runner, ghostty: nil).open()
            #expect(failure == "diarchy-terminal is not installed. Open Settings and choose Install on This Mac.")
            #expect(runner.calls.isEmpty)
        }
    }

    @Test func aTerminalThatDoesNotOpenReportsWhy() async throws {
        try await withTempDirAsync { root in
            let paths = try Self.installedHome(root)
            let runner = Self.runner(exit: 1, stderr: "Unable to find application named 'Terminal'\n")
            let failure = await TerminalLauncher(paths: paths, runner: runner, ghostty: nil).open()
            #expect(failure == "Could not open a terminal: Unable to find application named 'Terminal'")
        }
    }
}
