import DiarchyCore
import Foundation

/// The bytes of the files channel, section 5. The frame is the media channel's; a payload is at most `FileLimits.payload`.
extension FileMessage {
    /// `nil` for a type that this version does not know. A name that is not one throws, like any other broken payload.
    public init?(_ frame: WireFrame) throws(WireError) {
        guard frame.payload.count <= FileLimits.payload else { throw .payloadTooLarge(frame.payload.count) }
        var fields = PayloadReader(frame.payload, type: frame.type)
        let broken = WireError.malformed(type: frame.type)
        switch Character(UnicodeScalar(frame.type)) {
        case "H":
            let version = try fields.integer(UInt16.self)
            self = .hello(protocol: version, version: Self.text(&fields))
        case "P": self = .ping(token: try fields.integer(UInt64.self))
        case "p": self = .pong(token: try fields.integer(UInt64.self))
        case "K":
            let edge = Int(try fields.integer(UInt8.self))
            guard edge < Self.edges.count else { throw broken }
            self = .settings(hostEdge: Self.edges[edge], carry: try fields.flag())
        case "B": self = .hand(down: try fields.flag())
        case "O":
            guard let mode = FileOfferMode(rawValue: try fields.integer(UInt8.self)) else { throw broken }
            self = .offer(mode, try Self.records(fields.remainder(), type: frame.type))
        case "I":
            let width = try fields.integer(UInt16.self)
            let height = try fields.integer(UInt16.self)
            let scale = try fields.integer(UInt8.self)
            let pixels = fields.remainder()
            guard pixels.count == Int(width) * Int(height) * 4 else { throw broken }
            self = .picture(DragPicture(width: width, height: height, scale: scale, pixels: pixels))
        case "T": self = .taken
        case "E": self = .entries(try Self.records(fields.remainder(), type: frame.type))
        case "Y":
            let entries = try fields.integer(UInt32.self)
            let bytes = try fields.integer(UInt64.self)
            self = .listed(entries: entries, bytes: bytes, leftOut: try fields.integer(UInt32.self))
        case "D":
            let entry = try fields.integer(UInt32.self)
            let offset = try fields.integer(UInt64.self)
            let piece = fields.remainder()
            guard piece.count <= FileLimits.piece else { throw broken }
            self = .data(entry: entry, offset: offset, piece)
        case "F":
            let entry = try fields.integer(UInt32.self)
            self = .fileEnd(entry: entry, complete: try fields.flag())
        case "A": self = .arrived(bytes: try fields.integer(UInt64.self))
        case "V": self = .back
        case "R":
            guard let result = FileResult(rawValue: try fields.integer(UInt8.self)) else { throw broken }
            self = .result(result, reason: Self.text(&fields))
        case "X": self = .stop(reason: Self.text(&fields))
        default: return nil
        }
    }

    public func frame(stream: UInt32) -> WireFrame {
        var payload = Data()
        let type: Character
        switch self {
        case .hello(let number, let version):
            type = "H"
            payload.appendInteger(number)
            payload.append(contentsOf: version.utf8)
        case .ping(let token):
            type = "P"
            payload.appendInteger(token)
        case .pong(let token):
            type = "p"
            payload.appendInteger(token)
        case .settings(let hostEdge, let carry):
            type = "K"
            payload.append(UInt8(Self.edges.firstIndex(of: hostEdge)!))
            payload.append(carry ? 1 : 0)
        case .hand(let down):
            type = "B"
            payload.append(down ? 1 : 0)
        case .offer(let mode, let items):
            type = "O"
            payload.append(mode.rawValue)
            items.forEach { $0.append(to: &payload) }
        case .picture(let picture):
            type = "I"
            payload.reserveCapacity(5 + picture.pixels.count)
            payload.appendInteger(picture.width)
            payload.appendInteger(picture.height)
            payload.append(picture.scale)
            payload.append(picture.pixels)
        case .taken: type = "T"
        case .entries(let entries):
            type = "E"
            entries.forEach { $0.append(to: &payload) }
        case .listed(let entries, let bytes, let leftOut):
            type = "Y"
            payload.appendInteger(entries)
            payload.appendInteger(bytes)
            payload.appendInteger(leftOut)
        case .data(let entry, let offset, let piece):
            type = "D"
            payload.reserveCapacity(12 + piece.count)
            payload.appendInteger(entry)
            payload.appendInteger(offset)
            payload.append(piece)
        case .fileEnd(let entry, let complete):
            type = "F"
            payload.appendInteger(entry)
            payload.append(complete ? 1 : 0)
        case .arrived(let bytes):
            type = "A"
            payload.appendInteger(bytes)
        case .back: type = "V"
        case .result(let result, let reason):
            type = "R"
            payload.append(result.rawValue)
            payload.append(contentsOf: reason.utf8)
        case .stop(let reason):
            type = "X"
            payload.append(contentsOf: reason.utf8)
        }
        return WireFrame(type: type.asciiValue!, stream: stream, payload: payload)
    }

    /// The Host's edge in `K`, by its number.
    private static let edges: [KVMSide] = [.left, .right, .top, .bottom]

    private static func text(_ fields: inout PayloadReader) -> String {
        String(decoding: fields.remainder(), as: UTF8.self)
    }

    /// The entry records that fill `data`.
    private static func records(_ data: Data, type: UInt8) throws(WireError) -> [FileEntry] {
        let broken = WireError.malformed(type: type)
        var entries: [FileEntry] = []
        var at = data.startIndex
        while at < data.endIndex {
            guard data.endIndex - at >= FileEntry.headerSize else { throw broken }
            var fields = PayloadReader(data[at..<at + FileEntry.headerSize], type: type)
            let number = try fields.integer(UInt32.self)
            let folder = try fields.integer(UInt32.self)
            let kind = try fields.integer(UInt8.self)
            let flags = try fields.integer(UInt8.self)
            let size = try fields.integer(UInt64.self)
            let modified = try fields.integer(Int64.self)
            let start = at + FileEntry.headerSize
            let end = start + Int(try fields.integer(UInt16.self))
            guard kind <= 1, end <= data.endIndex else { throw broken }
            let bytes = data[start..<end]
            let name = String(decoding: bytes, as: UTF8.self)
            // Decoding replaces what is not UTF-8, so the bytes differ then.
            guard name.utf8.elementsEqual(bytes), FileName.isValid(name) else { throw broken }
            entries.append(FileEntry(
                number: number, folder: folder, isFolder: kind == 1, executable: flags & 1 != 0, size: size,
                modified: modified, name: name))
            at = end
        }
        return entries
    }
}

extension FileEntry {
    fileprivate static let headerSize = 28

    /// The bytes of its record.
    var recordSize: Int { Self.headerSize + name.utf8.count }

    fileprivate func append(to data: inout Data) {
        data.appendInteger(number)
        data.appendInteger(folder)
        data.append(isFolder ? 1 : 0)
        data.append(executable ? 1 : 0)
        data.appendInteger(size)
        data.appendInteger(modified)
        data.appendInteger(UInt16(clamping: name.utf8.count))
        data.append(contentsOf: name.utf8)
    }
}

/// Names of files and folders as they travel.
enum FileName {
    /// The longest name that the disks of both computers take, in bytes.
    static let limit = 255

    /// One component of a path and nothing else: what a sink may create.
    static func isValid(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= limit
            && !name.utf8.contains(0) && !name.utf8.contains(UInt8(ascii: "/"))
    }

    /// `name` for 1, then `name 2`, `name 3`: before the extension of a file (`a 2.tar.gz`), at the end of a folder. The
    /// stem is shortened when the result would be too long.
    static func numbered(_ name: String, _ number: Int, isFolder: Bool) -> String {
        guard number > 1 else { return name }
        var stem = name[...]
        var suffix = ""
        // A leading dot starts a hidden name, not an extension.
        if !isFolder, let dot = name.lastIndex(of: "."), dot != name.startIndex {
            stem = name[..<dot]
            if stem.lowercased().hasSuffix(".tar"), stem.count > 4 { stem = stem.dropLast(4) }
            suffix = String(name[stem.endIndex...])
        }
        let added = " \(number)"
        // An extension that leaves no room for a stem is part of the stem.
        if suffix.utf8.count + added.utf8.count >= limit {
            stem = name[...]
            suffix = ""
        }
        while stem.utf8.count + added.utf8.count + suffix.utf8.count > limit { stem = stem.dropLast() }
        return stem + added + suffix
    }
}
