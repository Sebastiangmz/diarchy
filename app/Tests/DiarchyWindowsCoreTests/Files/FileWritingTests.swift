import Foundation
import Testing
import os

@testable import DiarchyWindowsCore

private func entry(_ number: UInt32, _ name: String, in folder: UInt32 = 0, size: UInt64 = 0) -> FileEntry {
    FileEntry(
        number: number, folder: folder, isFolder: false, executable: false, size: size, modified: 0, name: name)
}

private func folder(_ number: UInt32, _ name: String, in parent: UInt32 = 0) -> FileEntry {
    FileEntry(number: number, folder: parent, isFolder: true, executable: false, size: 0, modified: 0, name: name)
}

/// How the wait for an item ended: nil while it has not.
private final class Wait: Sendable {
    private let state = OSAllocatedUnfairLock<Result<Void, any Error>?>(initialState: nil)

    init(_ arriving: any FileArriving, item: Int) {
        Task {
            do {
                try await arriving.complete(item: item)
                state.withLock { $0 = .success(()) }
            } catch {
                state.withLock { $0 = .failure(error) }
            }
        }
    }

    var succeeded: Bool? {
        state.withLock { $0.map { if case .success = $0 { true } else { false } } }
    }

    func end() async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while succeeded == nil {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
        return succeeded!
    }
}

struct FileWritingTests {
    private let cache: URL
    private let drop: URL
    private let sent = Sent()
    private let transfers: FileTransfers

    init() throws {
        cache = try Scratch.make()
        drop = try Scratch.make().appendingPathComponent("Drop/from-host", isDirectory: true)
        transfers = FileTransfers(cache: cache, drop: drop)
    }

    private func receive(_ items: [FileEntry], free: Int64? = nil) throws -> any FileArriving {
        let maker = free.map { free in FileTransfers(cache: cache, drop: drop, freeSpace: { _ in free }) } ?? transfers
        return try maker.receive(items, on: 2, through: sent.send)
    }

    @Test func nothingHasItsNameBeforeItIsComplete() async throws {
        let arriving = try receive([
            FileEntry(
                number: 1, folder: 0, isFolder: false, executable: true, size: 4, modified: 1_700_000_000_123_456_789,
                name: "run"),
            folder(2, "tree"),
        ])
        let file = arriving.addresses[0], tree = arriving.addresses[1]
        #expect(file.lastPathComponent == "run" && tree.lastPathComponent == "tree")
        try arriving.receive(.data(entry: 1, offset: 0, Data("ab".utf8)))
        try arriving.receive(.data(entry: 1, offset: 2, Data("cd".utf8)))
        #expect(!file.exists && !arriving.isComplete(item: 0))
        let waiting = Wait(arriving, item: 0)
        try arriving.receive(.fileEnd(entry: 1, complete: true))
        #expect(try await waiting.end())
        #expect(arriving.isComplete(item: 0) && file.content == Data("abcd".utf8))
        #expect(file.mode == 0o755 && file.modified! == (1_700_000_000, 123_456_789))

        // A folder is not complete before the list is, even when all of it that is known has arrived.
        try arriving.receive(.entries([folder(3, "inner", in: 2), entry(4, "empty", in: 3)]))
        try arriving.receive(.fileEnd(entry: 4, complete: true))
        #expect(!tree.exists && !arriving.isComplete(item: 1))
        try arriving.receive(.listed(entries: 4, bytes: 4, leftOut: 7))
        #expect(arriving.isComplete(item: 1) && arriving.leftOut == 7)
        #expect(tree.appendingPathComponent("inner/empty").content == Data())
        #expect(tree.appendingPathComponent("inner/empty").mode == 0o644)
        #expect(tree.modified! == (0, 0) && tree.appendingPathComponent("inner").modified! == (0, 0))
        #expect(tree.mode == 0o755)
    }

    @Test func namesThatTheDiskTakesForOneAreNumbered() throws {
        let arriving = try receive([
            entry(1, "a.tar.gz"), entry(2, "A.TAR.GZ"), entry(3, "a.tar.gz"), folder(4, "v1.0"), folder(5, "V1.0"),
            entry(6, "caf\u{e9}"), entry(7, "cafe\u{301}"),
        ])
        #expect(
            arriving.items.map(\.name) == [
                "a.tar.gz", "A 2.TAR.GZ", "a 3.tar.gz", "v1.0", "V1.0 2", "caf\u{e9}", "cafe\u{301} 2",
            ])
        #expect(arriving.addresses.map(\.lastPathComponent) == arriving.items.map(\.name))
        try arriving.receive(
            .entries([entry(8, "x", in: 4), entry(9, "X", in: 4), folder(10, "x", in: 4), entry(11, ".h", in: 4)]))
        try arriving.receive(.entries([entry(12, ".H", in: 4)]))
        for number: UInt32 in [1, 2, 3, 6, 7, 8, 9, 11, 12] {
            try arriving.receive(.fileEnd(entry: number, complete: true))
        }
        try arriving.receive(.listed(entries: 12, bytes: 0, leftOut: 0))
        #expect((0..<7).allSatisfy { arriving.addresses[$0].exists })
        // `x` went to the folder, which arrived before either file.
        #expect(arriving.addresses[3].names == [".H 2", ".h", "X 3", "x", "x 2"].sorted())
    }

    @Test func aTakenNameOfTheLongestKindIsShortenedForItsNumber() throws {
        let long = String(repeating: "a", count: 251) + ".txt"
        let arriving = try receive([entry(1, long), entry(2, long)])
        for number: UInt32 in [1, 2] { try arriving.receive(.fileEnd(entry: number, complete: true)) }
        #expect(arriving.items[1].name == String(repeating: "a", count: 249) + " 2.txt")
        #expect(arriving.addresses.map(\.exists) == [true, true])
    }

    @Test func anItemNameMayNotBeSomethingElse() {
        for name in ["", ".", "..", "a/b", "../a"] {
            #expect(throws: FileProblem.self) { _ = try receive([entry(1, name)]) }
        }
        #expect(throws: FileProblem.self) { _ = try receive([]) }
        #expect(throws: FileProblem.self) { _ = try receive([entry(1, "a", in: 2)]) }
        #expect(throws: FileProblem.self) { _ = try receive([entry(1, "a"), entry(1, "b")]) }
        #expect(throws: FileProblem.self) { _ = try receive([entry(0, "a")]) }
        #expect(throws: FileProblem.self) { _ = try receive((1...1001).map { entry($0, "\($0)") }) }
        // Nothing of a refused transfer stays.
        #expect(cache.names.isEmpty)
    }

    @Test(arguments: [
        FileMessage.entries([entry(3, "..", in: 2)]),
        .entries([entry(3, "a/../../b", in: 2)]),
        .entries([entry(3, "child", in: 1)]),
        .entries([entry(3, "child", in: 9)]),
        .entries([entry(3, "loose")]),
        .entries([entry(1, "again", in: 2)]),
        .data(entry: 9, offset: 0, Data("a".utf8)),
        .data(entry: 2, offset: 0, Data("a".utf8)),
        .data(entry: 1, offset: 1, Data("a".utf8)),
        .data(entry: 1, offset: 0, Data("abcd".utf8)),
        .fileEnd(entry: 1, complete: true),
        .fileEnd(entry: 1, complete: false),
        .fileEnd(entry: 2, complete: true),
    ])
    func whatCannotBeEndsTheTransfer(_ message: FileMessage) async throws {
        let arriving = try receive([entry(1, "file", size: 3), folder(2, "folder")])
        let waiting = Wait(arriving, item: 0)
        #expect(throws: FileProblem.self) { try arriving.receive(message) }
        #expect(try await waiting.end() == false)
        FileTransfers.emptyTrash()
        #expect(cache.names.count == 1 && cache.appendingPathComponent(cache.names[0]).names.isEmpty)
        // What still comes is thrown away.
        try arriving.receive(.data(entry: 1, offset: 0, Data("abc".utf8)))
        try arriving.receive(.fileEnd(entry: 1, complete: true))
        #expect(!arriving.addresses[0].exists)
    }

    @Test func theEntriesOfATransferHaveALimit() throws {
        let arriving = try receive([folder(1, "folder")])
        let many = (2...UInt32(FileLimits.entries)).map { entry($0, "\($0)", in: 1) }
        try arriving.receive(.entries(many))
        #expect(throws: FileProblem.self) {
            try arriving.receive(.entries([entry(UInt32(FileLimits.entries) + 1, "more", in: 1)]))
        }
    }

    @Test func halfAGigabyteStaysFree() throws {
        let free = FileLimits.keepFree + 100
        #expect(throws: FileProblem.self) { _ = try receive([entry(1, "big", size: 101)], free: free) }
        let arriving = try receive([folder(1, "f"), entry(2, "small", size: 60)], free: free)
        #expect(throws: FileProblem.self) { try arriving.receive(.entries([entry(3, "more", in: 1, size: 41)])) }
    }

    @Test func theHostHearsHowMuchArrivedEveryQuarterMegabyteAndAtTheEnd() throws {
        let size = 600 << 10
        let arriving = try receive([entry(1, "a", size: UInt64(size))])
        var offset = 0
        while offset < size {
            let piece = min(64 << 10, size - offset)
            try arriving.receive(.data(entry: 1, offset: UInt64(offset), Data(count: piece)))
            offset += piece
        }
        #expect(sent.messages == [.arrived(bytes: 256 << 10), .arrived(bytes: 512 << 10)])
        #expect(arriving.progress == FileProgress(done: UInt64(size), total: nil))
        try arriving.receive(.listed(entries: 1, bytes: UInt64(size), leftOut: 0))
        try arriving.receive(.fileEnd(entry: 1, complete: true))
        #expect(sent.messages.last == .arrived(bytes: UInt64(size)) && sent.streams == [2])
        #expect(arriving.progress == FileProgress(done: UInt64(size), total: UInt64(size)))
    }

    /// The Host counts a transfer as done only with a confirmation that comes after it has sent everything.
    @Test func theLastConfirmationComesOnceAlsoWhenItSaysNothingNew() throws {
        // Empty things only, and a file that ends before the list is complete.
        let empty = try receive([entry(1, "empty")])
        try empty.receive(.fileEnd(entry: 1, complete: true))
        #expect(sent.messages.isEmpty)
        try empty.receive(.listed(entries: 1, bytes: 0, leftOut: 0))
        #expect(sent.messages == [.arrived(bytes: 0)])

        // A size that a confirmation on the way has already named.
        let whole = try receive([folder(1, "f")])
        try whole.receive(.entries([entry(2, "a", in: 1, size: 256 << 10)]))
        try whole.receive(.listed(entries: 2, bytes: 256 << 10, leftOut: 0))
        for piece: UInt64 in 0..<4 {
            try whole.receive(.data(entry: 2, offset: piece * 65536, Data(count: 64 << 10)))
        }
        try whole.receive(.fileEnd(entry: 2, complete: true))
        let confirmed = FileMessage.arrived(bytes: 256 << 10)
        #expect(sent.messages == [.arrived(bytes: 0), confirmed, confirmed])

        // A folder with nothing in it is complete with the list.
        let bare = try receive([folder(1, "bare")])
        try bare.receive(.listed(entries: 1, bytes: 0, leftOut: 0))
        #expect(sent.messages == [.arrived(bytes: 0), confirmed, confirmed, .arrived(bytes: 0)])
    }

    /// Deleting thousands of files takes long, and the caller may be the main thread in the middle of a drag.
    @Test func whatIsThrownAwayIsGoneAtOnceAndDeletedLater() throws {
        let discarded = try receive([folder(1, "tree")])
        try discarded.receive(.entries([entry(2, "inside", in: 1)]))
        try discarded.receive(.fileEnd(entry: 2, complete: true))
        try discarded.receive(.listed(entries: 2, bytes: 0, leftOut: 0))
        let failed = try receive([entry(1, "half", size: 2)])
        try failed.receive(.data(entry: 1, offset: 0, Data("a".utf8)))

        let gate = DispatchSemaphore(value: 0)
        FileTransfers.trash.async { gate.wait() }
        defer { gate.signal() }
        discarded.discard()
        failed.fail(FileProblem("The connection ended."))
        #expect(!discarded.addresses[0].exists)
        let waiting = cache.names.filter { $0.hasPrefix(".") }.map { cache.appendingPathComponent($0).names }
        #expect(waiting.sorted { $0.count < $1.count }.map(\.count) == [1, 1])
        #expect(Set(waiting.flatMap { $0 }) == ["tree", "1"])

        gate.signal()
        FileTransfers.emptyTrash()
        #expect(cache.names == [failed.addresses[0].deletingLastPathComponent().lastPathComponent])
    }

    @Test func aFailureKeepsWhatIsCompleteAndTellsWhoWaits() async throws {
        let arriving = try receive([entry(1, "whole", size: 1), entry(2, "half", size: 2)])
        try arriving.receive(.data(entry: 1, offset: 0, Data("a".utf8)))
        try arriving.receive(.fileEnd(entry: 1, complete: true))
        try arriving.receive(.data(entry: 2, offset: 0, Data("b".utf8)))
        let waiting = Wait(arriving, item: 1)
        arriving.fail(FileProblem("The connection ended."))
        #expect(try await waiting.end() == false)
        #expect(try await Wait(arriving, item: 0).end())
        #expect(arriving.addresses[0].content == Data("a".utf8) && !arriving.addresses[1].exists)
        FileTransfers.emptyTrash()
        #expect(cache.names.count == 1 && !cache.names[0].hasPrefix("."))
    }

    @Test func aDiscardedTransferLeavesNothing() async throws {
        let arriving = try receive([entry(1, "whole"), entry(2, "half", size: 2)])
        try arriving.receive(.fileEnd(entry: 1, complete: true))
        let waiting = Wait(arriving, item: 1)
        arriving.discard()
        #expect(try await waiting.end() == false)
        #expect(try await Wait(arriving, item: 0).end() == false)
        FileTransfers.emptyTrash()
        #expect(!arriving.isComplete(item: 0) && cache.names.isEmpty)
    }

    @Test func itemsGoToDropUnderFreeNamesOnceTheyAreComplete() async throws {
        let arriving = try receive([entry(1, "a.txt", size: 1), folder(2, "tree"), entry(3, "other")])
        try FileManager.default.createDirectory(at: drop, withIntermediateDirectories: true)
        try drop.file("a.txt", Data("old".utf8))
        try drop.folder("tree")
        try FileManager.default.createSymbolicLink(
            atPath: drop.appendingPathComponent("tree 2").path, withDestinationPath: "nowhere")
        try arriving.receive(.entries([entry(4, "inside", in: 2)]))
        try arriving.receive(.data(entry: 1, offset: 0, Data("n".utf8)))

        let moving = Task { try await arriving.moveToDrop(items: [0, 1]) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(drop.names == ["a.txt", "tree", "tree 2"])
        try arriving.receive(.fileEnd(entry: 1, complete: true))
        try arriving.receive(.fileEnd(entry: 4, complete: true))
        try arriving.receive(.listed(entries: 4, bytes: 1, leftOut: 0))
        let moved = try await moving.value
        #expect(moved.map(\.lastPathComponent) == ["a 2.txt", "tree 3"])
        #expect(drop.appendingPathComponent("a 2.txt").content == Data("n".utf8))
        #expect(drop.appendingPathComponent("a.txt").content == Data("old".utf8))
        #expect(drop.appendingPathComponent("tree 3").names == ["inside"])
        #expect(Array(arriving.addresses.prefix(2)).map(\.path) == moved.map(\.path))
        // Once is enough.
        #expect(try await arriving.moveToDrop(items: [0]) == [moved[0]])
    }

    @Test func aTransferThatFailsMovesWhatIsCompleteAndSaysSo() async throws {
        let arriving = try receive([entry(1, "half", size: 1), entry(2, "whole")])
        try arriving.receive(.fileEnd(entry: 2, complete: true))
        let moving = Task { try await arriving.moveToDrop(items: [0, 1]) }
        try await Task.sleep(for: .milliseconds(100))
        arriving.fail(FileProblem("The connection ended."))
        await #expect(throws: FileProblem.self) { _ = try await moving.value }
        #expect(drop.names == ["whole"])
    }

    @Test func oldTransfersGoAndKeptOnesStayADayFromTheirDrop() throws {
        let kept = try receive([entry(1, "a")]), old = try receive([entry(1, "b")])
        let halfDone = try receive([entry(1, "c", size: 1)])
        for arriving in [kept, old] { try arriving.receive(.fileEnd(entry: 1, complete: true)) }
        func age(_ url: URL) throws {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -25 * 3600)],
                ofItemAtPath: url.deletingLastPathComponent().path)
        }
        try age(kept.addresses[0])
        try age(old.addresses[0])
        kept.keep()
        try halfDone.receive(.data(entry: 1, offset: 0, Data("c".utf8)))
        try cache.folder(".12345-earlier")
        // An hourly round leaves what is half done alone.
        FileTransfers.sweep(cache, atStart: false)
        FileTransfers.emptyTrash()
        #expect(kept.addresses[0].exists && !old.addresses[0].exists)
        #expect(cache.names.filter { $0.hasPrefix(".") }.count == 2)
        // A new start has nobody who would finish what an earlier run left.
        _ = FileTransfers(cache: cache, drop: drop)
        #expect(!cache.appendingPathComponent(".12345-earlier").exists && kept.addresses[0].exists)
        try halfDone.receive(.fileEnd(entry: 1, complete: true))
        #expect(halfDone.addresses[0].content == Data("c".utf8))
    }
}
