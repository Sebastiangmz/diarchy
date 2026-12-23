import Foundation
import Testing
@testable import DiarchyCore

@Suite struct HostMetricsTests {
    private static let paths = Paths(home: URL(fileURLWithPath: "/tmp/diarchy-test-home", isDirectory: true), payload: nil)

    /// The envelope as `diarchy-host metrics` prints it for a hybrid laptop.
    static let envelope =
        #"{"schema":1,"ok":true,"command":"metrics","uptime_s":532800,"lid_closed":true,"#
        + #""battery":{"percent":71,"state":"charging","ac":true},"cpu":{"load_pct":12,"temp_c":54},"#
        + #""memory":{"used_bytes":9341553869,"total_bytes":16106127360},"#
        + #""disk":{"used_bytes":227633266688,"total_bytes":999653638144},"#
        + #""gpus":[{"name":"Intel GPU","driver":"i915","asleep":false,"util_pct":null,"temp_c":null,"mem_used_bytes":null,"mem_total_bytes":null},"#
        + #"{"name":"NVIDIA GPU","driver":"nvidia","asleep":true,"util_pct":null,"temp_c":null,"mem_used_bytes":null,"mem_total_bytes":null}],"#
        + #""services":[{"name":"sync.service","scope":"user","state":"active"},{"name":"backup.service","scope":"user","state":"inactive"}]}"#

    private static func metrics(_ fields: String) throws -> HostMetrics {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(HostMetrics.self, from: Data("{\(fields)}".utf8))
    }

    private static func row(_ id: HostPanelRow.ID, in fields: String) throws -> HostPanelRow {
        try #require(try metrics(fields).rows.first { $0.id == id })
    }

    @Test func asksTheHostAgentAndDecodesItsAnswer() async throws {
        let runner = FakeCommandRunner()
        runner.when({ _ in true }, return: .success(CommandResult(exitCode: 0, stdout: Self.envelope + "\n")))
        let metrics = try await HostAgentClient(runner: runner, paths: Self.paths).metrics()

        let call = try #require(runner.calls.first)
        #expect(call.arguments == ["--", "~/.local/bin/diarchy-host", "metrics"])
        #expect(call.executable == Self.paths.localBin("diarchy-ssh"))
        #expect(metrics.rows.map { "\($0.title): \($0.value)" } == [
            "Battery: 71 %, charging", "CPU: 12 %, 54 °C", "Memory: 8.7 of 15 GB", "Disk: 212 of 931 GB",
            "Intel GPU: Awake", "NVIDIA GPU: Asleep", "Services: 1 running, stopped: backup",
            "Uptime: 6 d 4 h, lid closed",
        ])
        #expect(metrics.rows.allSatisfy { !$0.needsAttention })
    }

    @Test func everyValueMayBeNull() throws {
        for fields in [
            "",
            #""uptime_s":null,"lid_closed":null,"battery":null,"cpu":null,"memory":null,"disk":null,"gpus":null,"services":null"#,
            #""cpu":{"load_pct":null,"temp_c":null},"memory":{"used_bytes":null,"total_bytes":null},"#
                + #""disk":{"used_bytes":null,"total_bytes":null},"gpus":[]"#,
        ] {
            let rows = try Self.metrics(fields).rows
            #expect(rows.map(\.title) == ["CPU", "Memory", "Disk", "Services", "Uptime"])
            #expect(rows.allSatisfy { $0.value == "—" && !$0.needsAttention && $0.fraction == nil })
            #expect(rows.allSatisfy { $0.spoken == "\($0.title), not available." })
        }
    }

    @Test(arguments: [
        (#""percent":71,"state":"discharging","ac":false"#, "71 %, on battery"),
        (#""percent":100,"state":"full","ac":true"#, "100 %, full"),
        (#""percent":80,"state":"idle","ac":true"#, "80 %, not charging"),
        (#""percent":55,"state":null,"ac":true"#, "55 %, plugged in"),
        (#""percent":null,"state":"charging","ac":true"#, "charging"),
        (#""percent":40,"state":null,"ac":null"#, "40 %"),
    ])
    func batteryText(fields: String, expected: String) throws {
        #expect(try Self.row(.battery, in: #""battery":{\#(fields)}"#).value == expected)
    }

    @Test(arguments: [
        (#""percent":19,"state":"discharging","ac":false"#, true),
        (#""percent":19,"state":"discharging","ac":null"#, true),
        (#""percent":20,"state":"discharging","ac":false"#, false),
        (#""percent":5,"state":"charging","ac":true"#, false),
        (#""percent":5,"state":"idle","ac":true"#, false),
        (#""percent":5,"state":null,"ac":null"#, false),
    ])
    func aLowBatteryNeedsAttentionOnlyWithoutPower(fields: String, attention: Bool) throws {
        #expect(try Self.row(.battery, in: #""battery":{\#(fields)}"#).needsAttention == attention)
    }

    @Test func temperaturesAboveNinetyNeedAttention() throws {
        #expect(try !Self.row(.cpu, in: #""cpu":{"load_pct":1,"temp_c":90}"#).needsAttention)
        #expect(try Self.row(.cpu, in: #""cpu":{"load_pct":1,"temp_c":91}"#).needsAttention)
        #expect(try Self.row(.gpu(0), in: #""gpus":[{"name":"NVIDIA GPU","asleep":false,"temp_c":91}]"#).needsAttention)
    }

    @Test func aDiskOverNinetyPercentNeedsAttention() throws {
        #expect(try !Self.row(.disk, in: #""disk":{"used_bytes":90,"total_bytes":100}"#).needsAttention)
        let full = try Self.row(.disk, in: #""disk":{"used_bytes":91,"total_bytes":100}"#)
        #expect(full.needsAttention)
        #expect(full.fraction == 0.91)
    }

    @Test func largeDisksReadInTerabytes() throws {
        let row = try Self.row(.disk, in: #""disk":{"used_bytes":1319413953331,"total_bytes":2199023255552}"#)
        #expect(row.value == "1.2 of 2 TB")
    }

    @Test func anAwakeGpuShowsLoadTemperatureAndMemory() throws {
        let row = try Self.row(
            .gpu(0),
            in: #""gpus":[{"name":"NVIDIA GPU","asleep":false,"util_pct":12,"temp_c":45,"#
                + #""mem_used_bytes":1288490189,"mem_total_bytes":8585740288}]"#)
        #expect(row.value == "12 %, 45 °C, 1.2 of 8 GB")
        #expect(row.spoken == "NVIDIA GPU, 12 percent busy, 45 degrees Celsius, 1.2 of 8 GB of memory used.")
    }

    @Test func failedServicesAreNamed() throws {
        let row = try Self.row(
            .services,
            in: #""services":[{"name":"bluetooth.service","scope":"system","state":"failed"},"#
                + #"{"name":"backup.timer","scope":"user","state":"failed"},"#
                + #"{"name":"sync.service","scope":"user","state":"active"}]"#)
        #expect(row.value == "Failed: bluetooth, backup.timer")
        #expect(row.needsAttention)
        #expect(row.spoken == "2 services failed: bluetooth, backup.timer.")
    }

    @Test(arguments: [
        ("", "No failed services"),
        (#"{"name":"a.service","scope":"user","state":"active"},{"name":"b.service","scope":"user","state":"active"}"#,
         "2 running"),
        (#"{"name":"a.service","scope":"user","state":"inactive"}"#, "Stopped: a"),
    ])
    func healthyServicesAreSummarised(services: String, expected: String) throws {
        let row = try Self.row(.services, in: #""services":[\#(services)]"#)
        #expect(row.value == expected)
        #expect(!row.needsAttention)
    }

    @Test(arguments: [(30, "under 1 min"), (720, "12 min"), (15_120, "4 h 12 min"), (532_800, "6 d 4 h")])
    func uptimeText(seconds: Int, expected: String) throws {
        #expect(try Self.row(.uptime, in: #""uptime_s":\#(seconds)"#).value == expected)
    }

    @Test func eachRowReadsAsOneSentence() throws {
        let spoken = try Self.metrics(
            #""battery":{"percent":71,"state":"charging","ac":true},"cpu":{"load_pct":12,"temp_c":54},"#
                + #""memory":{"used_bytes":9341553869,"total_bytes":16106127360},"uptime_s":532800,"lid_closed":true,"#
                + #""gpus":[{"name":"NVIDIA GPU","asleep":true}]"#
        ).rows.map(\.spoken)
        #expect(spoken.contains("Battery, 71 percent, charging."))
        #expect(spoken.contains("CPU, 12 percent busy, 54 degrees Celsius."))
        #expect(spoken.contains("Memory, 8.7 of 15 GB used."))
        #expect(spoken.contains("NVIDIA GPU, asleep."))
        #expect(spoken.contains("Uptime, 6 days 4 hours, lid closed."))
    }
}
