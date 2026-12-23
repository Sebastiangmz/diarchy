import Foundation

/// A window of the Host, as the control channel lists it. Spec section 5.
public struct HostWindow: Codable, Equatable, Identifiable, Sendable {
    /// Hyprland's address. It stays the same as long as the window lives.
    public var address: String
    /// Identifies the window for the capture.
    public var toplevel: String
    /// The application identifier, for example `foot`.
    public var applicationClass: String
    public var title: String
    public var workspace: String
    public var monitor: String
    /// Logical pixels.
    public var width: Int
    public var height: Int
    public var focused: Bool
    public var terminal: Bool
    /// It is on the canvas, so the Mac shows it.
    public var taken: Bool

    public var id: String { address }

    public init(
        address: String, toplevel: String, applicationClass: String, title: String, workspace: String, monitor: String,
        width: Int, height: Int, focused: Bool, terminal: Bool, taken: Bool
    ) {
        self.address = address
        self.toplevel = toplevel
        self.applicationClass = applicationClass
        self.title = title
        self.workspace = workspace
        self.monitor = monitor
        self.width = width
        self.height = height
        self.focused = focused
        self.terminal = terminal
        self.taken = taken
    }

    private enum CodingKeys: String, CodingKey {
        case address, toplevel, applicationClass = "class", title, workspace, monitor, width, height, focused, terminal, taken
    }
}

/// Where a taken window is on the Host, in the logical pixels of its layout.
public struct Placement: Codable, Equatable, Sendable {
    public var address: String
    public var toplevel: String
    public var output: String
    public var x: Int
    public var y: Int
    /// What the window really has, which can differ from what was asked for.
    public var width: Int
    public var height: Int
    public var scale: Int

    public init(address: String, toplevel: String, output: String, x: Int, y: Int, width: Int, height: Int, scale: Int) {
        self.address = address
        self.toplevel = toplevel
        self.output = output
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.scale = scale
    }
}

extension Placement {
    /// Sizes are divided by the scale, so a placement without size from a broken Host is not read at all.
    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            address: try fields.decode(String.self, forKey: .address),
            toplevel: try fields.decode(String.self, forKey: .toplevel),
            output: try fields.decode(String.self, forKey: .output), x: try fields.decode(Int.self, forKey: .x),
            y: try fields.decode(Int.self, forKey: .y), width: try fields.decode(Int.self, forKey: .width),
            height: try fields.decode(Int.self, forKey: .height), scale: try fields.decode(Int.self, forKey: .scale))
        guard width > 0, height > 0, scale > 0 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "no size"))
        }
    }
}

/// A screen of the Mac, for `hello`: points and backing scale.
public struct MacScreen: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var scale: Int

    public init(width: Int, height: Int, scale: Int) {
        self.width = width
        self.height = height
        self.scale = scale
    }
}
