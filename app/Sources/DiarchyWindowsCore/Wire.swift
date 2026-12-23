import Foundation

/// Why bytes of the media channel cannot be read.
public enum WireError: Error, Equatable, Sendable {
    /// A header announces more than `WireFrame.maxPayload`.
    case payloadTooLarge(Int)
    /// The payload of this message type is too short or not what the type needs.
    case malformed(type: UInt8)
}

/// One message of the media channel: a header of 9 bytes (payload size u32, type u8, stream u32, big endian) and the
/// payload. Spec section 6.
public struct WireFrame: Equatable, Sendable {
    public static let headerSize = 9
    public static let maxPayload = 32 << 20

    public var type: UInt8
    public var stream: UInt32
    public var payload: Data

    public init(type: UInt8, stream: UInt32, payload: Data = Data()) {
        self.type = type
        self.stream = stream
        self.payload = payload
    }

    public func encoded() -> Data {
        var data = Data(capacity: Self.headerSize + payload.count)
        data.appendInteger(UInt32(payload.count))
        data.append(type)
        data.appendInteger(stream)
        data.append(payload)
        return data
    }
}

/// Cuts a byte stream into frames. Bytes may arrive in pieces of any size.
public struct WireReader: Sendable {
    private var buffer = Data()

    public init() {}

    /// The frames completed by `bytes`, in order. After an error the stream cannot be read any further.
    public mutating func read(_ bytes: Data) throws(WireError) -> [WireFrame] {
        buffer.append(bytes)
        var frames: [WireFrame] = []
        var start = buffer.startIndex
        while buffer.endIndex - start >= WireFrame.headerSize {
            var header = PayloadReader(buffer[start..<start + WireFrame.headerSize], type: 0)
            let size = Int(try header.integer(UInt32.self))
            let type = try header.integer(UInt8.self)
            let stream = try header.integer(UInt32.self)
            guard size <= WireFrame.maxPayload else { throw .payloadTooLarge(size) }
            let body = start + WireFrame.headerSize
            guard buffer.endIndex - body >= size else { break }
            frames.append(WireFrame(type: type, stream: stream, payload: Data(buffer[body..<body + size])))
            start = body + size
        }
        buffer = start == buffer.endIndex ? Data() : Data(buffer[start...])
        return frames
    }
}

/// Reads the fields of one payload in order.
struct PayloadReader {
    private var rest: Data
    private let type: UInt8

    init(_ data: Data, type: UInt8) {
        rest = data
        self.type = type
    }

    mutating func integer<Value: FixedWidthInteger>(_: Value.Type) throws(WireError) -> Value {
        let size = MemoryLayout<Value>.size
        guard rest.count >= size else { throw .malformed(type: type) }
        var value: Value = 0
        for byte in rest.prefix(size) { value = value << 8 | Value(truncatingIfNeeded: byte) }
        rest = rest.dropFirst(size)
        return value
    }

    mutating func flag() throws(WireError) -> Bool { try integer(UInt8.self) != 0 }

    /// Everything not read yet.
    mutating func remainder() -> Data {
        defer { rest = Data() }
        return Data(rest)
    }
}

extension Data {
    mutating func appendInteger(_ value: some FixedWidthInteger) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
