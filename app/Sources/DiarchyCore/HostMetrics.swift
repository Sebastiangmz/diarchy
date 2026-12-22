import Foundation

/// The payload of `diarchy-host metrics`: the host as the menu's panel shows it. Every value can be `null`.
public struct HostMetrics: Equatable, Sendable, Decodable {
    public struct Battery: Equatable, Sendable, Decodable {
        public var percent: Double?
        /// `charging`, `discharging`, `full` or `idle`.
        public var state: String?
        public var ac: Bool?
    }

    public struct CPU: Equatable, Sendable, Decodable {
        public var loadPct: Double?
        public var tempC: Double?
    }

    /// Memory or disk.
    public struct Space: Equatable, Sendable, Decodable {
        public var usedBytes: Double?
        public var totalBytes: Double?
    }

    public struct GPU: Equatable, Sendable, Decodable {
        public var name: String?
        public var asleep: Bool?
        public var utilPct: Double?
        public var tempC: Double?
        public var memUsedBytes: Double?
        public var memTotalBytes: Double?
    }

    public struct Service: Equatable, Sendable, Decodable {
        public var name: String
        /// `user` or `system`.
        public var scope: String
        /// `active`, `failed` or `inactive`.
        public var state: String
    }

    public var uptimeS: Double?
    public var lidClosed: Bool?
    public var battery: Battery?
    public var cpu: CPU?
    public var memory: Space?
    public var disk: Space?
    public var gpus: [GPU]?
    public var services: [Service]?

    public init() {}
}

extension HostAgentClient {
    /// Short timeout: the panel asks again in a few seconds anyway.
    public func metrics() async throws(HostAgentError) -> HostMetrics {
        try await call(["metrics"], timeout: 8, as: HostMetrics.self).payload
    }
}

// MARK: - Rows

/// One line of the host panel.
public struct HostPanelRow: Equatable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable {
        case battery, cpu, memory, disk
        case gpu(Int)
        case services, uptime
    }

    public var id: Kind
    /// SF Symbol name.
    public var symbol: String
    public var title: String
    public var value: String
    /// Share in use, for the lines with a capacity bar.
    public var fraction: Double?
    public var needsAttention: Bool
    /// The whole line as one sentence, for VoiceOver.
    public var spoken: String
}

extension HostMetrics {
    private static let lowBatteryPercent = 20.0
    private static let hotCelsius = 90.0
    private static let fullDiskFraction = 0.9
    private static let unknown = "—"

    public var rows: [HostPanelRow] {
        var rows: [HostPanelRow] = []
        if let battery { rows.append(Self.batteryRow(battery)) }
        rows.append(cpuRow)
        rows.append(Self.spaceRow(.memory, symbol: "memorychip", title: "Memory", memory, attentionAbove: nil))
        rows.append(
            Self.spaceRow(.disk, symbol: "internaldrive", title: "Disk", disk, attentionAbove: Self.fullDiskFraction))
        rows += (gpus ?? []).enumerated().map { Self.gpuRow($0.offset, $0.element) }
        rows.append(servicesRow)
        rows.append(uptimeRow)
        return rows
    }

    private static func row(
        _ id: HostPanelRow.Kind, symbol: String, title: String, value: [String], spoken: [String],
        fraction: Double? = nil, needsAttention: Bool = false
    ) -> HostPanelRow {
        HostPanelRow(
            id: id, symbol: symbol, title: title, value: value.isEmpty ? unknown : value.joined(separator: ", "),
            fraction: fraction, needsAttention: needsAttention,
            spoken: ([title] + (spoken.isEmpty ? ["not available"] : spoken)).joined(separator: ", ") + ".")
    }

    private static func batteryRow(_ battery: Battery) -> HostPanelRow {
        let state: String? =
            switch battery.state {
            case "charging": "charging"
            case "discharging": "on battery"
            case "full": "full"
            case "idle": "not charging"
            default: battery.ac.map { $0 ? "plugged in" : "on battery" }
            }
        let withoutPower = battery.ac == false || (battery.ac == nil && battery.state == "discharging")
        let percent = battery.percent.map(rounded)
        let symbol =
            if battery.state == "charging" {
                "battery.100percent.bolt"
            } else {
                switch battery.percent ?? 100 {
                case ..<13: "battery.0percent"
                case ..<38: "battery.25percent"
                case ..<63: "battery.50percent"
                case ..<88: "battery.75percent"
                default: "battery.100percent"
                }
            }
        return row(
            .battery, symbol: symbol, title: "Battery",
            value: [percent.map { "\($0) %" }, state].compactMap { $0 },
            spoken: [percent.map { "\($0) percent" }, state].compactMap { $0 },
            needsAttention: withoutPower && (battery.percent ?? 100) < lowBatteryPercent)
    }

    private var cpuRow: HostPanelRow {
        let load = cpu?.loadPct.map(Self.rounded)
        let temperature = cpu?.tempC.map(Self.rounded)
        return Self.row(
            .cpu, symbol: "cpu", title: "CPU",
            value: [load.map { "\($0) %" }, temperature.map { "\($0) °C" }].compactMap { $0 },
            spoken: [load.map { "\($0) percent busy" }, temperature.map { "\($0) degrees Celsius" }]
                .compactMap { $0 },
            needsAttention: (cpu?.tempC ?? 0) > Self.hotCelsius)
    }

    private static func spaceRow(
        _ id: HostPanelRow.Kind, symbol: String, title: String, _ space: Space?, attentionAbove limit: Double?
    ) -> HostPanelRow {
        let text = amount(used: space?.usedBytes, total: space?.totalBytes)
        let fraction: Double? =
            if let used = space?.usedBytes, let total = space?.totalBytes, total > 0 {
                min(max(used / total, 0), 1)
            } else {
                nil
            }
        var needsAttention = false
        if let limit, let fraction { needsAttention = fraction > limit }
        return row(
            id, symbol: symbol, title: title, value: text.map { [$0] } ?? [],
            spoken: text.map { ["\($0) used"] } ?? [], fraction: fraction, needsAttention: needsAttention)
    }

    private static func gpuRow(_ index: Int, _ gpu: GPU) -> HostPanelRow {
        let title = gpu.name ?? "GPU"
        if gpu.asleep == true {
            return row(.gpu(index), symbol: "display", title: title, value: ["Asleep"], spoken: ["asleep"])
        }
        let load = gpu.utilPct.map(rounded)
        let temperature = gpu.tempC.map(rounded)
        let memory = amount(used: gpu.memUsedBytes, total: gpu.memTotalBytes)
        var value = [load.map { "\($0) %" }, temperature.map { "\($0) °C" }, memory].compactMap { $0 }
        var spoken = [
            load.map { "\($0) percent busy" }, temperature.map { "\($0) degrees Celsius" },
            memory.map { "\($0) of memory used" },
        ].compactMap { $0 }
        if value.isEmpty, gpu.asleep == false {
            value = ["Awake"]
            spoken = ["awake"]
        }
        return row(
            .gpu(index), symbol: "display", title: title, value: value, spoken: spoken,
            needsAttention: (gpu.tempC ?? 0) > hotCelsius)
    }

    /// Failed units are named; otherwise the user's own services are summarised.
    private var servicesRow: HostPanelRow {
        var value: [String] = []
        var spoken: [String] = []
        var failed: [String] = []
        if let services {
            func name(_ service: Service) -> String {
                service.name.hasSuffix(".service") ? String(service.name.dropLast(".service".count)) : service.name
            }
            failed = services.filter { $0.state == "failed" }.map(name)
            let running = services.count { $0.state == "active" }
            let stopped = services.filter { $0.state == "inactive" }.map(name)
            if failed.isEmpty {
                value = [
                    running > 0 ? "\(running) running" : nil,
                    stopped.isEmpty ? nil : "\(running > 0 ? "stopped" : "Stopped"): \(stopped.joined(separator: ", "))",
                ].compactMap { $0 }
                if value.isEmpty { value = ["No failed services"] }
                spoken = value.map { $0.prefix(1).lowercased() + $0.dropFirst() }
            } else {
                value = ["Failed: \(failed.joined(separator: ", "))"]
            }
        }
        var row = Self.row(
            .services, symbol: "gearshape.2", title: "Services", value: value, spoken: spoken,
            needsAttention: !failed.isEmpty)
        if !failed.isEmpty {
            row.spoken = "\(Self.count(failed.count, "service")) failed: \(failed.joined(separator: ", "))."
        }
        return row
    }

    private var uptimeRow: HostPanelRow {
        var value: [String] = []
        var spoken: [String] = []
        if let uptimeS {
            let minutes = Int(uptimeS) / 60
            let (days, hours, rest) = (minutes / 1440, minutes / 60 % 24, minutes % 60)
            if days > 0 {
                value.append("\(days) d \(hours) h")
                spoken.append("\(Self.count(days, "day")) \(Self.count(hours, "hour"))")
            } else if hours > 0 {
                value.append("\(hours) h \(rest) min")
                spoken.append("\(Self.count(hours, "hour")) \(Self.count(rest, "minute"))")
            } else if rest > 0 {
                value.append("\(rest) min")
                spoken.append(Self.count(rest, "minute"))
            } else {
                value.append("under 1 min")
                spoken.append("under 1 minute")
            }
        }
        if lidClosed == true {
            value.append("lid closed")
            spoken.append("lid closed")
        }
        return Self.row(.uptime, symbol: "clock", title: "Uptime", value: value, spoken: spoken)
    }

    private static func count(_ number: Int, _ noun: String) -> String {
        "\(number) \(noun)\(number == 1 ? "" : "s")"
    }

    private static func rounded(_ value: Double) -> Int { Int(value.rounded()) }

    /// `8.7 of 15 GB`: binary units, as `free` and `df` count them; terabytes from 1024 GB up.
    private static func amount(used: Double?, total: Double?) -> String? {
        guard let used, let total, total > 0 else { return nil }
        let gigabyte = Double(1 << 30)
        let (unit, label) = total >= 1024 * gigabyte ? (1024 * gigabyte, "TB") : (gigabyte, "GB")
        func number(_ bytes: Double) -> String {
            let value = bytes / unit
            let tenths = (value * 10).rounded() / 10
            guard tenths < 10, tenths != tenths.rounded() else { return String(Int(value.rounded())) }
            return String(format: "%.1f", tenths)
        }
        return "\(number(used)) of \(number(total)) \(label)"
    }
}
