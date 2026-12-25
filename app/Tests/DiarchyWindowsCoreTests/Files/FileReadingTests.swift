import Foundation
import Testing

@testable import DiarchyWindowsCore

struct FileReadingTests {
    private let sent = Sent()

    private func send(_ urls: [URL], mode: FileOfferMode = .carry) throws -> any FileSending {
        try FileTransfers(cache: Scratch.make(), drop: Scratch.make()).send(urls, mode: mode, on: 5, through: sent.send)
    }

    private func items() -> [FileEntry] {
        guard case .offer(_, let items) = sent.messages.first else { return [] }
        return items
    }

    private var listedEverything: [FileEntry] {
        sent.messages.flatMap { message -> [FileEntry] in
            guard case .entries(let entries) = message else { return [] }
            return entries
        }
    }

    @Test func theItemsAreOfferedAtOnceAsTheyAre() throws {
        let source = try Scratch.make()
        // Decomposed, as the Mac writes many names.
        let file = try source.file("cafe\u{301}.sh", Data("abc".utf8), mode: 0o755, modified: 1_700_000_000)
        let folder = try source.folder("-folder")
        let sending = try send([file, folder], mode: .folder)
        defer { sending.stop() }
        guard case .offer(.folder, let items) = sent.messages.first else {
            Issue.record("no offer")
            return
        }
        #expect(sent.streams == [5])
        #expect(items.map(\.number) == [1, 2] && items.map(\.folder) == [0, 0])
        #expect(items[0].name.utf8.elementsEqual("caf\u{e9}.sh".utf8))
        #expect(items[0].size == 3 && items[0].executable && !items[0].isFolder)
        #expect(items[0].modified == 1_700_000_000_000_000_000)
        #expect(items[1].name == "-folder" && items[1].isFolder && items[1].size == 0)
        #expect(sending.originals == [file, folder])
    }

    @Test func theListHoldsEveryFolderBeforeItsContentAndCountsAllThatIsSent() async throws {
        let source = try Scratch.make()
        let folder = try source.folder("top")
        try folder.file("one", Data("12".utf8))
        let inner = try folder.folder("inner")
        try inner.file("two", Data("345".utf8))
        try inner.folder("empty")
        try FileManager.default.createSymbolicLink(at: inner.appendingPathComponent("link"), withDestinationURL: source)
        mkfifo(inner.appendingPathComponent("pipe").path, 0o600)
        let item = try source.file("loose", Data("6".utf8))
        let link = source.appendingPathComponent("item-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: item)

        let sending = try send([folder, item, link])
        try await sent.until { $0.ends.count == 3 }
        let all = items() + listedEverything
        #expect(all.map(\.number) == Array(1...UInt32(all.count)))
        #expect(all.map(\.name).sorted() == ["empty", "inner", "loose", "one", "top", "two"])
        for entry in all where entry.folder != 0 {
            #expect(all.first { $0.number == entry.folder }?.isFolder == true && entry.folder < entry.number)
        }
        let listed = try #require(sent.listed)
        #expect(listed.entries == 6 && listed.bytes == 6 && listed.leftOut == 3)
        #expect(sent.ends == [true, true, true] && sent.dataBytes == 6)
        #expect(sending.progress == FileProgress(done: 0, total: 6))
        sending.arrived(bytes: 6)
        #expect(sending.progress == FileProgress(done: 6, total: 6))
    }

    @Test func aDragThatHasNothingToSendIsRefused() throws {
        let source = try Scratch.make()
        let link = source.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        #expect(throws: FileProblem.self) { _ = try send([link, source.appendingPathComponent("gone")]) }
        let file = try source.file("f")
        #expect(throws: FileProblem.self) { _ = try send(Array(repeating: file, count: 1001)) }
        #expect(sent.messages.isEmpty)
    }

    @Test func itStopsAtTheWindowUntilTheHostConfirms() async throws {
        let file = try Scratch.make().file("big", Data(count: 5 << 20))
        let sending = try send([file])
        try await sent.until { $0.dataBytes == 2 << 20 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(sent.dataBytes == 2 << 20 && sent.ends.isEmpty)
        sending.arrived(bytes: 1 << 20)
        try await sent.until { $0.dataBytes == 3 << 20 }
        sending.arrived(bytes: 3 << 20)
        try await sent.until { $0.ends == [true] }
        #expect(sent.dataBytes == 5 << 20)
    }

    @Test(arguments: [true, false])
    func aFileThatChangesWhileItIsReadIsNotComplete(_ grows: Bool) async throws {
        let file = try Scratch.make().file("log", Data(count: 3 << 20))
        let sending = try send([file])
        try await sent.until { $0.dataBytes == 2 << 20 }
        let handle = try FileHandle(forWritingTo: file)
        if grows {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(count: 100))
        } else {
            try handle.truncate(atOffset: 100)
        }
        try handle.close()
        sending.arrived(bytes: 2 << 20)
        try await sent.until { !$0.ends.isEmpty }
        #expect(sent.ends == [false])
        // Never more than was listed.
        #expect(sent.dataBytes <= 3 << 20)
    }

    @Test func nothingIsSentAfterStop() async throws {
        let file = try Scratch.make().file("big", Data(count: 5 << 20))
        let sending = try send([file])
        try await sent.until { $0.dataBytes == 2 << 20 }
        sending.stop()
        sending.arrived(bytes: 2 << 20)
        try await Task.sleep(for: .milliseconds(200))
        #expect(sent.dataBytes == 2 << 20 && sent.ends.isEmpty)
    }

    @Test func moreEntriesThanATransferTakesStopsIt() async throws {
        let folder = try Scratch.make().folder("many")
        for name in ["a", "b", "c"] { try folder.file(name, Data("x".utf8)) }
        // The folder and its three files.
        let sending = try FileReading([folder], mode: .carry, on: 5, limit: 3, through: sent.send)
        defer { sending.stop() }
        try await sent.until { if case .stop = $0.messages.last { true } else { false } }
        #expect(sent.listed == nil && sent.dataBytes == 0)
    }
}
