import Foundation
import Testing
import os

@testable import DiarchyWindowsCore

/// Files read on one side and written on the other, joined by the frames of section 5.
private final class Loopback: Sendable {
    private struct State {
        var sending: (any FileSending)?
        var arriving: (any FileArriving)?
        var confirmed: UInt64 = 0
        var problem: FileProblem?
        var data = 0
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let transfers: FileTransfers
    /// The connection goes after this many bytes of data.
    private let cut: Int

    init(cut: Int = .max) throws {
        transfers = try FileTransfers(cache: Scratch.make(), drop: Scratch.make())
        self.cut = cut
    }

    var problem: FileProblem? { state.withLockUnchecked { $0.problem } }

    func carry(_ urls: [URL]) throws -> (any FileSending, any FileArriving) {
        let sending = try transfers.send(urls, mode: .carry, on: 1) { self.deliver($0, on: $1) }
        let (arriving, confirmed) = state.withLockUnchecked { state in
            state.sending = sending
            return (state.arriving, state.confirmed)
        }
        sending.arrived(bytes: confirmed)
        return (sending, try #require(arriving))
    }

    private func deliver(_ message: FileMessage, on stream: UInt32) {
        do {
            var reader = WireReader()
            let frame = try #require(try reader.read(message.frame(stream: stream).encoded()).first)
            let read = try #require(try FileMessage(frame))
            if case .offer(_, let items) = read {
                let arriving = try transfers.receive(items, on: stream) { answer, _ in
                    guard case .arrived(let bytes) = answer else { return }
                    let sending = self.state.withLockUnchecked { state in
                        state.confirmed = bytes
                        return state.sending
                    }
                    sending?.arrived(bytes: bytes)
                }
                state.withLockUnchecked { $0.arriving = arriving }
                return
            }
            let (arriving, data, sending) = state.withLockUnchecked { state in
                if case .data(_, _, let piece) = read { state.data += piece.count }
                return (state.arriving, state.data, state.sending)
            }
            guard data <= cut else {
                sending?.stop()
                arriving?.fail(FileProblem("The connection ended."))
                return
            }
            try arriving?.receive(read)
        } catch {
            state.withLockUnchecked { $0.problem = error as? FileProblem ?? FileProblem("\(error)") }
        }
    }
}

/// Every entry below `folder`: path, mode, time and content. Names by their composed bytes: items of this disk are
/// decomposed by their addresses.
private func tree(_ folder: URL, _ prefix: String = "") -> [String] {
    folder.names.flatMap { name -> [String] in
        let url = folder.appendingPathComponent(name)
        var isFolder: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
        let path = prefix + name
        let time = url.modified.map { "\($0.0).\($0.1)" } ?? "-"
        let composed = Array(path.precomposedStringWithCanonicalMapping.utf8)
        let described = "\(composed) \(String(url.mode ?? 0, radix: 8)) \(time)"
        return isFolder.boolValue
            ? [described] + tree(url, path + "/")
            : [described + " \(url.content?.hashValue ?? 0) \(url.content?.count ?? -1)"]
    }
}

struct FileTransferTests {
    /// Names that are hard to keep: composed as they travel, so that the copy has the name of the address.
    private let names = [
        "caf\u{e9} \u{f1}o\u{f1}o", "#1 100% sure?", "  spaces  ", "-rf", ".env",
        String(repeating: "a", count: 251) + ".txt", "\u{1F600}.png",
    ]

    private func source() throws -> [URL] {
        let source = try Scratch.make()
        let top = try source.folder("tr\u{e9}e #%")
        let inner = try top.folder("-inner")
        for (index, name) in names.enumerated() {
            try inner.file(name, Data((0..<index * 70_000).map { UInt8(truncatingIfNeeded: $0) }))
        }
        try top.folder("empty folder")
        try top.file("empty file", modified: 1)
        try top.file("run.sh", Data("#!".utf8), mode: 0o755)
        let loose = try source.file("big.bin", Data((0..<5 << 20).map { UInt8(truncatingIfNeeded: $0 &* 31) }))
        for (folder, time) in [(inner, 1_111_111_111), (top, 1_222_222_222)] {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(time))], ofItemAtPath: folder.path)
        }
        return [top, loose, try source.file("z\u{e9}ro")]
    }

    @Test func aTreeArrivesAsItWas() async throws {
        let urls = try source()
        let loopback = try Loopback()
        let (sending, arriving) = try loopback.carry(urls)
        for item in urls.indices { try await arriving.complete(item: item) }
        #expect(loopback.problem == nil)
        let cache = arriving.addresses[0].deletingLastPathComponent()
        #expect(tree(cache) == tree(urls[0].deletingLastPathComponent()))
        // The address and the copy have the same name, to the byte.
        for address in arriving.addresses {
            #expect(cache.names.contains { $0.utf8.elementsEqual(address.lastPathComponent.utf8) })
        }
        let total = names.indices.reduce(0) { $0 + $1 * 70_000 } + 2 + 5 << 20
        #expect(arriving.progress == FileProgress(done: UInt64(total), total: UInt64(total)))
        #expect(sending.progress == arriving.progress)
    }

    @Test func aConnectionThatGoesLeavesOnlyWholeItems() async throws {
        let source = try Scratch.make()
        let first = try source.file("first", Data(count: 100_000))
        let folder = try source.folder("folder")
        try folder.file("inside", Data(count: 3 << 20))
        let loopback = try Loopback(cut: 1 << 20)
        let (_, arriving) = try loopback.carry([first, folder])
        try await arriving.complete(item: 0)
        await #expect(throws: FileProblem.self) { try await arriving.complete(item: 1) }
        #expect(arriving.addresses[0].content?.count == 100_000 && !arriving.addresses[1].exists)
        FileTransfers.emptyTrash()
        #expect(arriving.addresses[0].deletingLastPathComponent().names == ["first"])
        #expect(!arriving.addresses[0].deletingLastPathComponent().deletingLastPathComponent().names
            .contains { $0.hasPrefix(".") })
    }

    @Test func twentyThousandSmallFilesArrive() async throws {
        let folder = try Scratch.make().folder("many")
        var inner = folder
        for number in 0..<20_000 {
            if number % 500 == 0 { inner = try folder.folder("\(number)") }
            let descriptor = open(inner.appendingPathComponent("\(number)").path, O_CREAT | O_WRONLY, 0o644)
            _ = write(descriptor, "0123456789", 10)
            close(descriptor)
        }
        let loopback = try Loopback()
        let began = ContinuousClock.now
        let (_, arriving) = try loopback.carry([folder])
        // Looking at the item, which is all the hand waits for.
        #expect(ContinuousClock.now - began < .milliseconds(500))
        try await arriving.complete(item: 0)
        #expect(loopback.problem == nil && arriving.progress == FileProgress(done: 200_000, total: 200_000))
        let copy = arriving.addresses[0]
        #expect(copy.names.count == 40 && copy.names.reduce(0) { $0 + copy.appendingPathComponent($1).names.count } == 20_000)
    }
}
