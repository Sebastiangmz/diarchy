import Foundation

/// A request of the control channel. Spec section 5.
struct ControlRequest: Encodable {
    var id = 0
    var `do`: String
    var `protocol`: Int?
    var screens: [MacScreen]?
    var address: String?
    var width: Int?
    var height: Int?
    var scale: Int?
    var addresses: [String]?
    var `class`: String?
    var size: Int?

    static let version = 1

    static func hello(_ screens: [MacScreen]) -> ControlRequest {
        ControlRequest(do: "hello", protocol: version, screens: screens)
    }
}

/// A line from the Host: an answer (`id`) or an event (`event`), with the fields that either has.
struct HostLine: Decodable, Sendable {
    struct Failure: Decodable, Sendable {
        var code: String
        var message: String
    }

    var id: Int?
    var ok: Bool?
    var error: Failure?
    var event: String?
    var `protocol`: Int?
    var locked: Bool?
    var streaming: Bool?
    var windows: [HostWindow]?
    var window: HostWindow?
    var placement: Placement?
    var parent: String?
    var address: String?
    var reason: String?
    var width: Int?
    var height: Int?
    var jpeg: Data?
    var png: Data?
}

/// Cuts the control channel into lines.
struct LineReader: Sendable {
    static let limit = 8 << 20
    /// Never holds a newline, so only new bytes are searched.
    private var pending = Data()

    /// The lines completed by `bytes`; `nil` once a line is longer than the limit.
    mutating func read(_ bytes: Data) -> [Data]? {
        var lines: [Data] = []
        var rest = bytes[...]
        while let newline = rest.firstIndex(of: 0x0A) {
            pending.append(rest[rest.startIndex..<newline])
            guard pending.count <= Self.limit else { return nil }
            lines.append(pending)
            pending = Data()
            rest = rest[(newline + 1)...]
        }
        pending.append(rest)
        return pending.count <= Self.limit ? lines : nil
    }
}
