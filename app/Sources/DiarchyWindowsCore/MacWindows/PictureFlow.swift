import Foundation

/// The flow control of section 6, on the source's side: at most 2 pictures are on the way, and when there is room again the
/// newest one is sent. It holds pictures before they are encoded, because the sink cannot decode after one that was skipped.
public struct PictureFlow<Picture> {
    public struct Send {
        public var sequence: UInt32
        public var picture: Picture
        public var keyFrame: Bool

        public init(sequence: UInt32, picture: Picture, keyFrame: Bool) {
            self.sequence = sequence
            self.picture = picture
            self.keyFrame = keyFrame
        }
    }

    /// The last picture offered.
    public private(set) var newest: Picture?
    private var fresh = false
    private var keyFrameWanted = true
    private var onTheWay: [UInt32] = []
    private var sequence: UInt32 = 0

    public init() {}

    /// The window changed.
    public mutating func offer(_ picture: Picture) -> Send? {
        newest = picture
        fresh = true
        return next()
    }

    /// Covers the pictures before it, which arrive in order.
    public mutating func acknowledge(_ acknowledged: UInt32) -> Send? {
        onTheWay.removeAll { $0 <= acknowledged }
        return next()
    }

    /// The encoder gave nothing for this picture.
    public mutating func lost(_ lost: UInt32) -> Send? {
        onTheWay.removeAll { $0 == lost }
        return wantKeyFrame()
    }

    public mutating func wantKeyFrame() -> Send? {
        keyFrameWanted = true
        return next()
    }

    /// A new stream: nothing is on the way and the first picture is a key frame.
    public mutating func restart() -> Send? {
        onTheWay = []
        return wantKeyFrame()
    }

    private mutating func next() -> Send? {
        guard onTheWay.count < 2, fresh || keyFrameWanted, let newest else { return nil }
        sequence += 1
        onTheWay.append(sequence)
        let send = Send(sequence: sequence, picture: newest, keyFrame: keyFrameWanted)
        (fresh, keyFrameWanted) = (false, false)
        return send
    }
}

extension PictureFlow.Send: Equatable where Picture: Equatable {}

/// HEVC as VideoToolbox gives it, with a length before each unit, turned into the Annex B form of the protocol.
public enum AnnexB {
    /// `parameterSets` go in front, for a key frame. `nil` when a length does not fit the data.
    public static func stream(_ units: Data, lengthSize: Int, parameterSets: [Data]) -> Data? {
        let start: [UInt8] = [0, 0, 0, 1]
        var stream = Data(capacity: units.count + parameterSets.reduce(64) { $0 + $1.count + 4 })
        for set in parameterSets {
            stream.append(contentsOf: start)
            stream.append(set)
        }
        var position = units.startIndex
        while position < units.endIndex {
            guard units.endIndex - position > lengthSize else { return nil }
            var length = 0
            for byte in units[position..<position + lengthSize] { length = length << 8 | Int(byte) }
            position += lengthSize
            guard length > 0, length <= units.endIndex - position else { return nil }
            stream.append(contentsOf: start)
            stream.append(units[position..<position + length])
            position += length
        }
        return stream
    }
}
