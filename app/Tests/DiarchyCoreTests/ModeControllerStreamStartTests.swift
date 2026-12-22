import Foundation
import Testing

@testable import DiarchyCore

/// What a stream start asks the host for, and what it hands to `diarchy-stream`.
@Suite(.timeLimit(.minutes(1))) struct ModeControllerStreamStartTests {
    private struct Start {
        /// The words after `diarchy-host stream start`.
        var flags: [String]?
        var environment: [String: String]?
    }

    private func start(
        config: String?, screen: ScreenFacts? = nil, decodesAV1: Bool = false,
        payload: String = Fixtures.streamStart
    ) async throws -> Start {
        try await withTempDirAsync { home in
            let paths = Paths(home: home, payload: nil)
            if let config {
                try FileManager.default.createDirectory(
                    at: paths.configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(config.utf8).write(to: paths.configURL)
            }
            let runner = FakeCommandRunner()
            runner.when({ _ in true }, return: .success(CommandResult(exitCode: 0, stdout: payload + "\n")))
            runner.whenSpawn("diarchy-stream", returns: FakeChildProcess())
            let controller = ModeController(
                paths: paths, runner: runner, agent: HostAgentClient(runner: runner, paths: paths),
                isExecutable: { _ in true }, screen: { screen }, decodesAV1: decodesAV1)
            _ = await controller.setMode(.streaming)
            let call = runner.calls.first { $0.arguments.contains("start") }
            _ = await controller.setMode(.off)
            return Start(
                flags: call.map { Array($0.arguments.drop { $0 != "start" }.dropFirst()) },
                environment: runner.spawns.first?.environment)
        }
    }

    private static let base = """
        # Managed by Diarchy
        DIARCHY_SSH_USER=alice
        DIARCHY_LAN_HOST=192.0.2.10

        """

    private static let retina = ScreenFacts(pixelWidth: 2560, pixelHeight: 1600, scale: 2, maxFPS: 60)

    @Test func theConfiguredOutputAndAudioAreSentToTheHost() async throws {
        let config = Self.base + "DIARCHY_STREAM_OUTPUT=virtual\nDIARCHY_STREAM_AUDIO=0\n"
        let flags = try await start(config: config).flags
        #expect(
            flags == ["--output", "virtual", "--mode", "1920x1080@60", "--scale", "1", "--audio", "off"])
    }

    @Test(arguments: [nil, "not a config\n", "# Managed by Diarchy\nDIARCHY_SSH_USER=alice\n"])
    func aMissingOrBrokenConfigurationSendsTheDefaults(config: String?) async throws {
        let flags = try await start(config: config).flags
        #expect(flags == ["--output", "auto", "--mode", "1920x1080@60", "--scale", "1", "--audio", "on"])
    }

    @Test func automaticResolutionFollowsThisMacsScreenOnBothEnds() async throws {
        let config = Self.base + "DIARCHY_STREAM_RESOLUTION=auto\nDIARCHY_STREAM_FPS=120\n"
        let started = try await start(config: config, screen: Self.retina, decodesAV1: true)
        #expect(started.flags?.contains("2560x1600@60") == true)
        #expect(started.flags?.contains("1.6") == true)
        #expect(started.environment?["DIARCHY_STREAM_RESOLUTION"] == "2560x1600")
        #expect(started.environment?["DIARCHY_STREAM_FPS"] == "60")
        #expect(started.environment?["DIARCHY_STREAM_CODEC"] == "AV1")
    }

    @Test func theCodecFallsBackToHEVCWhenTheHostCannotEncodeAV1() async throws {
        let payload = Fixtures.streamStart.replacingOccurrences(of: #","av1""#, with: "")
        let started = try await start(config: Self.base, decodesAV1: true, payload: payload)
        #expect(started.environment?["DIARCHY_STREAM_CODEC"] == "HEVC")
    }

    @Test func diarchyStreamKeepsTheRestOfTheEnvironment() async throws {
        let environment = try #require(try await start(config: Self.base).environment)
        let ours = ["DIARCHY_STREAM_RESOLUTION", "DIARCHY_STREAM_FPS", "DIARCHY_STREAM_CODEC"]
        #expect(
            environment.filter { !ours.contains($0.key) }
                == ProcessInfo.processInfo.environment.filter { !ours.contains($0.key) })
    }
}
