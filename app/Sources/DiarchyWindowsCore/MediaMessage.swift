import Foundation

/// An encoded picture: HEVC in Annex B form. A key frame carries VPS, SPS and PPS.
public struct VideoPicture: Equatable, Sendable {
    public var sequence: UInt32
    /// When it was captured, in microseconds since the epoch, by the clock of the computer that captured it.
    public var capturedAt: UInt64
    /// Pixels.
    public var width: Int
    public var height: Int
    public var isKeyFrame: Bool
    public var data: Data

    public init(sequence: UInt32, capturedAt: UInt64, width: Int, height: Int, isKeyFrame: Bool, data: Data) {
        self.sequence = sequence
        self.capturedAt = capturedAt
        self.width = width
        self.height = height
        self.isKeyFrame = isKeyFrame
        self.data = data
    }
}

/// The pointer that the application wants over its window.
public enum RemoteCursor: Equatable, Sendable {
    case hidden
    case arrow
    /// `pixels` is BGRA with premultiplied alpha, `width * height * 4` bytes. The hotspot is in pixels.
    case picture(hotspotX: Int, hotspotY: Int, width: Int, height: Int, scale: Int, pixels: Data)
}

public struct WheelMotion: Equatable, Sendable {
    public enum Source: UInt8, Sendable { case wheel = 0, finger = 1, fingersLifted = 2 }

    /// Logical pixels. Positive: right and down.
    public var dx: Double
    public var dy: Double
    /// 120 for each notch of a wheel; 0 for a trackpad.
    public var stepsX: Int
    public var stepsY: Int
    public var source: Source

    public init(dx: Double, dy: Double, stepsX: Int = 0, stepsY: Int = 0, source: Source) {
        self.dx = dx
        self.dy = dy
        self.stepsX = stepsX
        self.stepsY = stepsY
        self.source = source
    }
}

/// A Mac window for the Host to show (`S`).
public struct ShowRequest: Codable, Equatable, Sendable {
    public var title: String
    public var app: String
    public var appID: String
    /// Points.
    public var width: Int
    public var height: Int
    public var scale: Int
    /// A terminal keeps Control combinations; see section 8.3 of the spec.
    public var terminal: Bool

    public init(title: String, app: String, appID: String, width: Int, height: Int, scale: Int, terminal: Bool) {
        self.title = title
        self.app = app
        self.appID = appID
        self.width = width
        self.height = height
        self.scale = scale
        self.terminal = terminal
    }

    private enum CodingKeys: String, CodingKey {
        case title, app, appID = "app_id", width, height, scale, terminal
    }
}

/// Everything the media channel carries. Spec section 6; a message and its frame convert into each other without loss,
/// apart from positions, which travel in 1/256 of a logical pixel.
public enum MediaMessage: Equatable, Sendable {
    public static let protocolVersion = 1

    case hello(protocol: Int, version: String)
    case ping(token: UInt64)
    case pong(token: UInt64, microseconds: UInt64)
    case capture(Placement)
    case geometry(Placement)
    case show(ShowRequest)
    case close(reason: String)
    case video(VideoPicture)
    case title(String)
    case cursor(RemoteCursor)
    case acknowledge(sequence: UInt32)
    case keyFrameRequest
    /// Logical pixels from the window's top left corner.
    case pointer(x: Double, y: Double)
    case pointerLeft
    /// An evdev code, `BTN_LEFT` is 272.
    case button(code: UInt16, pressed: Bool)
    case wheel(WheelMotion)
    /// An evdev code.
    case key(code: UInt16, pressed: Bool)
    case locks(caps: Bool, num: Bool)
    case focus(Bool)
    /// Pixels the sink can show.
    case viewSize(width: Int, height: Int)

    public func frame(stream: UInt32) -> WireFrame {
        var payload = Data()
        switch self {
        case .hello(let number, let version): payload = Self.json(Hello(protocol: number, version: version))
        case .ping(let token): payload.appendInteger(token)
        case .pong(let token, let microseconds):
            payload.appendInteger(token)
            payload.appendInteger(microseconds)
        case .capture(let placement), .geometry(let placement): payload = Self.json(placement)
        case .show(let request): payload = Self.json(request)
        case .close(let reason): payload = Self.json(Close(reason: reason))
        case .video(let picture):
            payload.reserveCapacity(17 + picture.data.count)
            payload.appendInteger(picture.sequence)
            payload.appendInteger(picture.capturedAt)
            payload.appendInteger(UInt16(clamping: picture.width))
            payload.appendInteger(UInt16(clamping: picture.height))
            payload.append(picture.isKeyFrame ? 1 : 0)
            payload.append(picture.data)
        case .title(let title): payload = Data(title.utf8)
        case .cursor(.hidden): payload.append(0)
        case .cursor(.arrow): payload.append(1)
        case .cursor(.picture(let hotspotX, let hotspotY, let width, let height, let scale, let pixels)):
            payload.append(2)
            payload.appendInteger(Int16(clamping: hotspotX))
            payload.appendInteger(Int16(clamping: hotspotY))
            payload.appendInteger(UInt16(clamping: width))
            payload.appendInteger(UInt16(clamping: height))
            payload.append(UInt8(clamping: scale))
            payload.append(pixels)
        case .acknowledge(let sequence): payload.appendInteger(sequence)
        case .keyFrameRequest, .pointerLeft: break
        case .pointer(let x, let y):
            payload.appendInteger(Self.fixed(x))
            payload.appendInteger(Self.fixed(y))
        case .button(let code, let pressed), .key(let code, let pressed):
            payload.appendInteger(code)
            payload.append(pressed ? 1 : 0)
        case .wheel(let motion):
            payload.appendInteger(Self.fixed(motion.dx))
            payload.appendInteger(Self.fixed(motion.dy))
            payload.appendInteger(Int16(clamping: motion.stepsX))
            payload.appendInteger(Int16(clamping: motion.stepsY))
            payload.append(motion.source.rawValue)
        case .locks(let caps, let num): payload.append((caps ? 1 : 0) | (num ? 2 : 0))
        case .focus(let focused): payload.append(focused ? 1 : 0)
        case .viewSize(let width, let height):
            payload.appendInteger(UInt16(clamping: width))
            payload.appendInteger(UInt16(clamping: height))
        }
        return WireFrame(type: letter, stream: stream, payload: payload)
    }

    /// `nil` for a type this version does not know: the receiver ignores it.
    public init?(_ frame: WireFrame) throws(WireError) {
        var fields = PayloadReader(frame.payload, type: frame.type)
        switch frame.type {
        case UInt8(ascii: "H"):
            let hello: Hello = try Self.decoded(frame)
            self = .hello(protocol: hello.protocol, version: hello.version)
        case UInt8(ascii: "P"): self = .ping(token: try fields.integer(UInt64.self))
        case UInt8(ascii: "p"):
            self = .pong(token: try fields.integer(UInt64.self), microseconds: try fields.integer(UInt64.self))
        case UInt8(ascii: "C"): self = .capture(try Self.decoded(frame))
        case UInt8(ascii: "G"): self = .geometry(try Self.decoded(frame))
        case UInt8(ascii: "S"): self = .show(try Self.decoded(frame))
        case UInt8(ascii: "X"):
            let close: Close = try Self.decoded(frame)
            self = .close(reason: close.reason)
        case UInt8(ascii: "V"):
            self = .video(
                VideoPicture(
                    sequence: try fields.integer(UInt32.self), capturedAt: try fields.integer(UInt64.self),
                    width: Int(try fields.integer(UInt16.self)), height: Int(try fields.integer(UInt16.self)),
                    isKeyFrame: try fields.integer(UInt8.self) & 1 != 0, data: fields.remainder()))
        case UInt8(ascii: "T"): self = .title(String(decoding: frame.payload, as: UTF8.self))
        case UInt8(ascii: "U"): self = .cursor(try Self.cursor(&fields, type: frame.type))
        case UInt8(ascii: "A"): self = .acknowledge(sequence: try fields.integer(UInt32.self))
        case UInt8(ascii: "I"): self = .keyFrameRequest
        case UInt8(ascii: "M"):
            self = .pointer(
                x: Self.pixels(try fields.integer(Int32.self)), y: Self.pixels(try fields.integer(Int32.self)))
        case UInt8(ascii: "L"): self = .pointerLeft
        case UInt8(ascii: "B"): self = .button(code: try fields.integer(UInt16.self), pressed: try fields.flag())
        case UInt8(ascii: "W"):
            let dx = Self.pixels(try fields.integer(Int32.self)), dy = Self.pixels(try fields.integer(Int32.self))
            let stepsX = Int(try fields.integer(Int16.self)), stepsY = Int(try fields.integer(Int16.self))
            guard let source = WheelMotion.Source(rawValue: try fields.integer(UInt8.self)) else {
                throw .malformed(type: frame.type)
            }
            self = .wheel(WheelMotion(dx: dx, dy: dy, stepsX: stepsX, stepsY: stepsY, source: source))
        case UInt8(ascii: "K"): self = .key(code: try fields.integer(UInt16.self), pressed: try fields.flag())
        case UInt8(ascii: "N"):
            let bits = try fields.integer(UInt8.self)
            self = .locks(caps: bits & 1 != 0, num: bits & 2 != 0)
        case UInt8(ascii: "F"): self = .focus(try fields.flag())
        case UInt8(ascii: "Z"):
            self = .viewSize(width: Int(try fields.integer(UInt16.self)), height: Int(try fields.integer(UInt16.self)))
        default: return nil
        }
    }

    private var letter: UInt8 {
        switch self {
        case .hello: UInt8(ascii: "H")
        case .ping: UInt8(ascii: "P")
        case .pong: UInt8(ascii: "p")
        case .capture: UInt8(ascii: "C")
        case .geometry: UInt8(ascii: "G")
        case .show: UInt8(ascii: "S")
        case .close: UInt8(ascii: "X")
        case .video: UInt8(ascii: "V")
        case .title: UInt8(ascii: "T")
        case .cursor: UInt8(ascii: "U")
        case .acknowledge: UInt8(ascii: "A")
        case .keyFrameRequest: UInt8(ascii: "I")
        case .pointer: UInt8(ascii: "M")
        case .pointerLeft: UInt8(ascii: "L")
        case .button: UInt8(ascii: "B")
        case .wheel: UInt8(ascii: "W")
        case .key: UInt8(ascii: "K")
        case .locks: UInt8(ascii: "N")
        case .focus: UInt8(ascii: "F")
        case .viewSize: UInt8(ascii: "Z")
        }
    }

    private struct Hello: Codable {
        var `protocol`: Int
        var version: String
    }

    private struct Close: Codable {
        var reason: String
    }

    private static func json(_ value: some Encodable) -> Data {
        // These types hold only strings, integers and booleans, which always encode.
        try! JSONEncoder().encode(value)
    }

    private static func decoded<Value: Decodable>(_ frame: WireFrame) throws(WireError) -> Value {
        do { return try JSONDecoder().decode(Value.self, from: frame.payload) } catch { throw .malformed(type: frame.type) }
    }

    private static func cursor(_ fields: inout PayloadReader, type: UInt8) throws(WireError) -> RemoteCursor {
        switch try fields.integer(UInt8.self) {
        case 0: return .hidden
        case 1: return .arrow
        case 2:
            let hotspotX = Int(try fields.integer(Int16.self)), hotspotY = Int(try fields.integer(Int16.self))
            let width = Int(try fields.integer(UInt16.self)), height = Int(try fields.integer(UInt16.self))
            let scale = Int(try fields.integer(UInt8.self)), pixels = fields.remainder()
            guard width > 0, height > 0, scale > 0, pixels.count == width * height * 4 else {
                throw .malformed(type: type)
            }
            return .picture(
                hotspotX: hotspotX, hotspotY: hotspotY, width: width, height: height, scale: scale, pixels: pixels)
        default: throw .malformed(type: type)
        }
    }

    private static func fixed(_ value: Double) -> Int32 { Int32(clamping: Int((value * 256).rounded())) }
    private static func pixels(_ value: Int32) -> Double { Double(value) / 256 }
}
