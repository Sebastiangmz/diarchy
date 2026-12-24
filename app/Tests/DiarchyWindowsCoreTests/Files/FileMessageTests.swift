import DiarchyCore
import Foundation
import Testing

@testable import DiarchyWindowsCore

private func bytes(_ hex: String) -> Data {
    let digits = Array(hex.filter { !$0.isWhitespace })
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
}

private func text(_ string: String) -> String { string.utf8.map { String(format: "%02x", $0) }.joined() }

/// One entry record of section 5, written field by field: number, folder, kind, flags, size, time, name length, name.
private func record(
    _ number: String, _ folder: String, _ kind: String, _ flags: String, _ size: String, _ modified: String,
    _ length: String, _ name: String
) -> String { number + folder + kind + flags + size + modified + length + name }

private let folderRecord = record(
    "00000001", "00000000", "01", "00", "0000000000000000", "ffffffffffffffff", "0002", "6469")
private let fileRecord = record(
    "00000002", "00000001", "00", "01", "0000000000010203", "17979cfe362a0000", "0003", "61c3a9")
private let folderEntry = FileEntry(
    number: 1, folder: 0, isFolder: true, executable: false, size: 0, modified: -1, name: "di")
private let fileEntry = FileEntry(
    number: 2, folder: 1, isFolder: false, executable: true, size: 0x10203, modified: 1_700_000_000_000_000_000,
    name: "a\u{e9}")

private struct Example: Sendable, CustomTestStringConvertible {
    var type: Character
    var payload: String
    var message: FileMessage
    /// The shorter lengths that still are a whole message of this type.
    var shorter: [Int] = []

    var testDescription: String { "\(type)" }
}

private let examples: [Example] = [
    Example(type: "H", payload: "0001" + text("0.4"), message: .hello(protocol: 1, version: "0.4"), shorter: [2, 3, 4]),
    Example(type: "P", payload: "000000000000002a", message: .ping(token: 42)),
    Example(type: "p", payload: "0102030405060708", message: .pong(token: 0x0102_0304_0506_0708)),
    Example(type: "K", payload: "0101", message: .settings(hostEdge: .right, carry: true)),
    Example(type: "K", payload: "0300", message: .settings(hostEdge: .bottom, carry: false)),
    Example(type: "B", payload: "01", message: .hand(down: true)),
    Example(
        type: "O", payload: "00" + folderRecord, message: .offer(.carry, [folderEntry]), shorter: [1]),
    Example(
        type: "I", payload: "0002" + "0001" + "02" + "0102030405060708",
        message: .picture(DragPicture(width: 2, height: 1, scale: 2, pixels: bytes("0102030405060708")))),
    Example(type: "T", payload: "", message: .taken),
    Example(
        type: "E", payload: folderRecord + fileRecord, message: .entries([folderEntry, fileEntry]),
        shorter: [0, folderRecord.count / 2]),
    Example(
        type: "Y", payload: "00000003" + "0000000000000100" + "00000001",
        message: .listed(entries: 3, bytes: 256, leftOut: 1)),
    Example(
        type: "D", payload: "00000002" + "0000000000010000" + text("hi"),
        message: .data(entry: 2, offset: 65536, Data("hi".utf8)), shorter: [12, 13]),
    Example(type: "F", payload: "0000000201", message: .fileEnd(entry: 2, complete: true)),
    Example(type: "A", payload: "0000000000040000", message: .arrived(bytes: 262144)),
    Example(type: "V", payload: "", message: .back),
    Example(
        type: "R", payload: "02" + text("In Drop"), message: .result(.inDrop, reason: "In Drop"),
        shorter: Array(1..<8)),
    Example(type: "X", payload: text("no"), message: .stop(reason: "no"), shorter: [0, 1]),
]

private func frame(_ type: Character, _ payload: Data) -> WireFrame {
    WireFrame(type: type.asciiValue!, stream: 7, payload: payload)
}

struct FileMessageTests {
    @Test(arguments: examples) private func readsAndWritesTheBytesOfSectionFive(_ example: Example) throws {
        let payload = bytes(example.payload)
        #expect(try FileMessage(frame(example.type, payload)) == example.message)
        #expect(example.message.frame(stream: 7) == frame(example.type, payload))
    }

    @Test(arguments: examples) private func aCutOffMessageIsRefused(_ example: Example) {
        let payload = bytes(example.payload)
        for length in 0..<payload.count {
            let read = Result { try FileMessage(frame(example.type, Data(payload.prefix(length)))) }
            let accepted = (try? read.get()) != nil
            #expect(accepted == example.shorter.contains(length), "\(length) bytes of \(example.type)")
        }
    }

    @Test(arguments: [
        "", "2e", "2e2e", "612f62", "6100", "ff", "c3", "eda080", String(repeating: "61", count: 256),
    ])
    func aNameThatIsNoNameIsRefused(_ name: String) {
        let length = String(format: "%04x", name.count / 2)
        let entry = record("00000001", "00000000", "00", "00", "0000000000000000", "0000000000000000", length, name)
        #expect(throws: WireError.malformed(type: 0x45)) { _ = try FileMessage(frame("E", bytes(entry))) }
        #expect(throws: WireError.malformed(type: 0x4F)) { _ = try FileMessage(frame("O", bytes("00" + entry))) }
    }

    @Test func aNameKeepsEveryCharacterThatIsAllowed() throws {
        for name in ["...", "-rf", "a b#%?", "\u{feff}x", String(repeating: "é", count: 127) + "a", "line\nbreak"] {
            var entry = fileEntry
            entry.name = name
            let sent = FileMessage.entries([entry]).frame(stream: 1)
            guard case .entries(let read) = try FileMessage(sent) else {
                Issue.record("not a list")
                continue
            }
            #expect(read.map { Array($0.name.utf8) } == [Array(name.utf8)])
        }
    }

    @Test(arguments: [
        ("K", "0401"), ("O", "02"), ("R", "04"),
        ("I", "000200010201020304"), ("I", "00000001020102030405060708"),
        (
            "E",
            record("00000001", "00000000", "02", "00", "0000000000000000", "0000000000000000", "0001", "61")
        ),
    ])
    func aValueThatDoesNotExistIsRefused(_ type: String, _ payload: String) {
        #expect(throws: WireError.self) { _ = try FileMessage(frame(Character(type), bytes(payload))) }
    }

    @Test func thePiecesAndMessagesHaveTheirLimits() throws {
        let head = bytes("00000001" + "0000000000000000")
        let piece = head + Data(count: 64 << 10)
        #expect(try FileMessage(frame("D", piece)) != nil)
        #expect(throws: WireError.self) { _ = try FileMessage(frame("D", piece + Data(count: 1))) }
        #expect(throws: WireError.payloadTooLarge((1 << 20) + 1)) {
            _ = try FileMessage(frame("X", Data(count: (1 << 20) + 1)))
        }
    }

    @Test func aTypeOfALaterVersionIsIgnored() throws {
        #expect(try FileMessage(frame("?", Data("new".utf8))) == nil)
    }
}
