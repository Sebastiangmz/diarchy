import Foundation

/// What Diarchy.app writes to the standard input of Diarchy Windows.app: one JSON object per line. When the input ends,
/// the helper gives every window back and exits.
public enum WindowsHelperCommand: Equatable, Sendable {
    /// Opens the overview, or closes it when it is open.
    case overview
    case giveBackAll
    /// Give everything back and disconnect until `resume`. The helper answers with the state `suspended` once the Host has
    /// its windows. `reason` is shown to the user.
    case suspend(reason: String)
    case resume
    /// Sent at the start and after each change.
    case settings(hostSide: String, kvm: Bool)
}

extension WindowsHelperCommand: Codable {
    private enum CodingKeys: String, CodingKey {
        case name = "do", reason, hostSide = "host_side", kvm
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(String.self, forKey: .name) {
        case "overview": self = .overview
        case "give_back_all": self = .giveBackAll
        case "suspend": self = .suspend(reason: try fields.decode(String.self, forKey: .reason))
        case "resume": self = .resume
        case "settings":
            self = .settings(
                hostSide: try fields.decode(String.self, forKey: .hostSide), kvm: try fields.decode(Bool.self, forKey: .kvm))
        default: throw DecodingError.dataCorruptedError(forKey: .name, in: fields, debugDescription: "unknown command")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .overview: try fields.encode("overview", forKey: .name)
        case .giveBackAll: try fields.encode("give_back_all", forKey: .name)
        case .suspend(let reason):
            try fields.encode("suspend", forKey: .name)
            try fields.encode(reason, forKey: .reason)
        case .resume: try fields.encode("resume", forKey: .name)
        case .settings(let hostSide, let kvm):
            try fields.encode("settings", forKey: .name)
            try fields.encode(hostSide, forKey: .hostSide)
            try fields.encode(kvm, forKey: .kvm)
        }
    }
}

/// What the helper writes to its standard output, one JSON object per line: at the start and after each change.
public struct WindowsHelperStatus: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case connecting, ready, locked, suspended, unavailable }

    public var state: State
    /// Why it is `unavailable` or `suspended`, for the user; empty otherwise.
    public var message: String
    /// Host windows that are on the Mac, and Mac windows that the Host shows.
    public var taken: Int
    public var sent: Int
    public var canRecordScreen: Bool
    public var canControl: Bool
    /// Why the shortcut of the overview does not work, for the user; empty when it does.
    public var shortcutProblem: String

    public init(
        state: State, message: String, taken: Int, sent: Int, canRecordScreen: Bool, canControl: Bool,
        shortcutProblem: String = ""
    ) {
        self.state = state
        self.message = message
        self.taken = taken
        self.sent = sent
        self.canRecordScreen = canRecordScreen
        self.canControl = canControl
        self.shortcutProblem = shortcutProblem
    }

    private enum CodingKeys: String, CodingKey {
        case state, message, taken, sent, canRecordScreen = "can_record_screen", canControl = "can_control"
        case shortcutProblem = "shortcut_problem"
    }
}
