import Foundation
import os

@testable import DiarchyWindowsCore

/// A folder of one test run for files; each call of `make` is a new one inside it.
enum Scratch {
    private static let root: URL = {
        atexit { try? FileManager.default.removeItem(at: Scratch.root) }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("diarchy-files-\(UUID().uuidString)", isDirectory: true)
    }()

    static func make() throws -> URL {
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

extension FileTransfers {
    /// Returns when everything that was thrown away so far is deleted.
    static func emptyTrash() { trash.sync {} }
}

extension URL {
    /// Writes `content`, with the mode and the time when given.
    @discardableResult
    func file(_ name: String, _ content: Data = Data(), mode: Int = 0o644, modified: Int = 1_600_000_000) throws -> URL {
        let url = appendingPathComponent(name)
        guard FileManager.default.createFile(atPath: url.path, contents: content) else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.setAttributes(
            [.posixPermissions: mode, .modificationDate: Date(timeIntervalSince1970: TimeInterval(modified))],
            ofItemAtPath: url.path)
        return url
    }

    @discardableResult
    func folder(_ name: String) throws -> URL {
        let url = appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    /// Every name in this folder, sorted by its bytes; hidden ones too.
    var names: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted {
            $0.utf8.lexicographicallyPrecedes($1.utf8)
        }
    }

    var exists: Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    var content: Data? { FileManager.default.contents(atPath: path) }

    var mode: Int? { (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? Int }

    /// Seconds and nanoseconds of the last change.
    var modified: (Int, Int)? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
    }
}

/// What one end of the channel sent, in order.
final class Sent: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [(FileMessage, UInt32)]())

    var send: @Sendable (FileMessage, UInt32) -> Void {
        { message, stream in self.state.withLock { $0.append((message, stream)) } }
    }

    var messages: [FileMessage] { state.withLock { $0.map(\.0) } }
    var streams: Set<UInt32> { state.withLock { Set($0.map(\.1)) } }

    var dataBytes: Int {
        messages.reduce(0) { if case .data(_, _, let piece) = $1 { $0 + piece.count } else { $0 } }
    }

    var listed: (entries: UInt32, bytes: UInt64, leftOut: UInt32)? {
        messages.lazy.compactMap { if case .listed(let e, let b, let l) = $0 { (e, b, l) } else { nil } }.first
    }

    /// Whether each file that ended was complete, in the order of their ends.
    var ends: [Bool] {
        messages.compactMap { if case .fileEnd(_, let complete) = $0 { complete } else { nil } }
    }

    func until(_ condition: (Sent) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(self) {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
