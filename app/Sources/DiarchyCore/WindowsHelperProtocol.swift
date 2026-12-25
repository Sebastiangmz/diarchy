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
    /// Sent at the start and after each change. `windows` and `files`: which of its two jobs the helper does.
    case settings(hostSide: String, kvm: Bool, windows: Bool, files: Bool)
    /// Stops a transfer of `FilesStatus`.
    case stopTransfer(id: UInt32)
}

extension WindowsHelperCommand: Codable {
    private enum CodingKeys: String, CodingKey {
        case name = "do", reason, hostSide = "host_side", kvm, windows, files, id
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
                hostSide: try fields.decode(String.self, forKey: .hostSide), kvm: try fields.decode(Bool.self, forKey: .kvm),
                windows: try fields.decode(Bool.self, forKey: .windows), files: try fields.decode(Bool.self, forKey: .files))
        case "stop_transfer": self = .stopTransfer(id: try fields.decode(UInt32.self, forKey: .id))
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
        case .settings(let hostSide, let kvm, let windows, let files):
            try fields.encode("settings", forKey: .name)
            try fields.encode(hostSide, forKey: .hostSide)
            try fields.encode(kvm, forKey: .kvm)
            try fields.encode(windows, forKey: .windows)
            try fields.encode(files, forKey: .files)
        case .stopTransfer(let id):
            try fields.encode("stop_transfer", forKey: .name)
            try fields.encode(id, forKey: .id)
        }
    }
}

/// The part of the status that is about dragging files.
public struct FilesStatus: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case off, connecting, ready, unavailable }

    /// One drag on its way.
    public struct Transfer: Codable, Equatable, Sendable, Identifiable {
        public var id: UInt32
        /// The first item, and how many there are.
        public var name: String
        public var items: Int
        public var toHost: Bool
        public var done: UInt64
        /// `nil` while the folders are still being read.
        public var total: UInt64?

        public init(id: UInt32, name: String, items: Int, toHost: Bool, done: UInt64, total: UInt64?) {
            self.id = id
            self.name = name
            self.items = items
            self.toHost = toHost
            self.done = done
            self.total = total
        }
    }

    public var state: State
    /// Why it is `unavailable`, for the user; empty otherwise.
    public var message: String
    public var transfers: [Transfer]

    public init(state: State, message: String = "", transfers: [Transfer] = []) {
        self.state = state
        self.message = message
        self.transfers = transfers
    }
}

/// A line of its own on the helper's standard output: something the user has to know, shown by Diarchy.app as a notification.
public struct WindowsHelperNotice: Codable, Equatable, Sendable {
    public struct Text: Codable, Equatable, Sendable {
        public var title: String
        public var body: String

        public init(title: String, body: String) {
            self.title = title
            self.body = body
        }
    }

    public var notice: Text

    public init(title: String, body: String) { notice = Text(title: title, body: body) }
}

/// What the helper writes to its standard output, one JSON object per line: at the start and after each change.
public struct WindowsHelperStatus: Codable, Equatable, Sendable {
    /// Of window passing; `off` when only files are on.
    public enum State: String, Codable, Sendable { case off, connecting, ready, locked, suspended, unavailable }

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
    public var files: FilesStatus

    public init(
        state: State, message: String, taken: Int, sent: Int, canRecordScreen: Bool, canControl: Bool,
        shortcutProblem: String = "", files: FilesStatus = FilesStatus(state: .off)
    ) {
        self.state = state
        self.message = message
        self.taken = taken
        self.sent = sent
        self.canRecordScreen = canRecordScreen
        self.canControl = canControl
        self.shortcutProblem = shortcutProblem
        self.files = files
    }

    private enum CodingKeys: String, CodingKey {
        case state, message, taken, sent, files, canRecordScreen = "can_record_screen", canControl = "can_control"
        case shortcutProblem = "shortcut_problem"
    }
}
