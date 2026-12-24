import Foundation
import os

/// Files of the Host that arrive on this Mac, section 8. Everything is created new, below folders made here and through
/// no link. An item is written in a hidden folder and moved to `<cache>/<transfer>/` once it is complete, so that its
/// address never leads to half of it. Where the disk takes two names for one, the second gets a number.
final class FileWriting: FileArriving {
    private struct Node: Sendable {
        var entry: FileEntry
        var item: Int
        var depth: Int
        /// Its name below the folder that holds it; a file has none on the disk before something of it arrived.
        var name: String
        var created = false
        var written: UInt64 = 0
        var done = false
    }

    private struct Item: Sendable {
        /// Where it is once it is complete.
        var address: URL
        /// Its files that have not ended.
        var unfinished = 0
        /// Itself and what it holds, where they are folders.
        var folders: [UInt32] = []
        var complete = false
        var moved = false
        var waiters: [CheckedContinuation<Void, any Error>] = []
    }

    private struct State: Sendable {
        var nodes: [UInt32: Node] = [:]
        var items: [Item] = []
        var written: UInt64 = 0
        var total: UInt64 = 0
        var confirmed: UInt64 = 0
        var listed = false
        var leftOut: UInt32 = 0
        var problem: FileProblem?
        var discarded = false
        /// The hidden folder, and what of it was opened last: the files of a folder follow each other.
        var hidden: Int32 = -1
        var folder: (number: UInt32, descriptor: Int32)?
        var file: (number: UInt32, descriptor: Int32)?
    }

    /// Folders in folders: far more than a person makes, and few enough to walk down to.
    private static let depthLimit = 512
    private static let broken = FileProblem("The host sent something unreadable. Update Diarchy on the host.")

    let items: [FileEntry]
    private let stream: UInt32
    private let kept: URL
    private let hidden: URL
    private let drop: URL
    private let freeSpace: @Sendable (URL) -> Int64
    private let send: @Sendable (FileMessage, UInt32) -> Void
    private let state: OSAllocatedUnfairLock<State>
    /// One move to Drop at a time.
    private let moving = NSLock()

    init(
        _ items: [FileEntry], on stream: UInt32, cache: URL, drop: URL,
        freeSpace: @escaping @Sendable (URL) -> Int64, through send: @escaping @Sendable (FileMessage, UInt32) -> Void
    ) throws(FileProblem) {
        guard !items.isEmpty else { throw Self.broken }
        guard items.count <= FileLimits.items else {
            throw FileProblem("Too many items at once. Take \(FileLimits.items) at most.")
        }
        var numbers: Set<UInt32> = []
        for entry in items {
            guard entry.number != 0, entry.folder == 0, numbers.insert(entry.number).inserted,
                FileName.isValid(entry.name)
            else { throw Self.broken }
        }
        let transfer = UUID().uuidString
        let kept = cache.appendingPathComponent(transfer, isDirectory: true)
        let hidden = cache.appendingPathComponent(FileTransfers.ownPrefix + transfer, isDirectory: true)
        var state = State()
        var named = items
        do throws(FileProblem) {
            for folder in [kept, hidden] {
                do {
                    try FileManager.default.createDirectory(
                        at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                } catch {
                    throw FileProblem("Cannot save the files on this Mac. Check the access to ~/Library/Caches.")
                }
            }
            state.hidden = open(hidden.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard state.hidden >= 0 else { throw Self.failure() }
            // The disk itself says which of the names are one to it.
            let names = hidden.appendingPathComponent("names", isDirectory: true)
            guard mkdir(names.path, 0o700) == 0 else { throw Self.failure() }
            for index in named.indices {
                named[index].name = try Self.claim(named[index].name, isFolder: named[index].isFolder) {
                    mkdir(names.appendingPathComponent($0).path, 0o700)
                }.name
            }
            try? FileManager.default.removeItem(at: names)
            for (index, entry) in named.enumerated() {
                state.items.append(Item(
                    address: kept.appendingPathComponent(entry.name, isDirectory: entry.isFolder)))
                try Self.add(entry, to: index, depth: 0, name: String(entry.number), in: &state)
            }
            try Self.checkSpace(state, freeSpace(hidden))
        } catch {
            Self.closeAll(&state)
            try? FileManager.default.removeItem(at: kept)
            try? FileManager.default.removeItem(at: hidden)
            throw error
        }
        self.items = named
        self.stream = stream
        self.kept = kept
        self.hidden = hidden
        self.drop = drop
        self.freeSpace = freeSpace
        self.send = send
        self.state = OSAllocatedUnfairLock(initialState: state)
    }

    deinit { state.withLock { Self.closeAll(&$0) } }

    var progress: FileProgress {
        state.withLock { FileProgress(done: $0.written, total: $0.listed ? $0.total : nil) }
    }

    var leftOut: UInt32 { state.withLock { $0.leftOut } }

    var addresses: [URL] { state.withLock { $0.items.map(\.address) } }

    func isComplete(item: Int) -> Bool {
        state.withLock { !$0.discarded && $0.items[item].complete }
    }

    func complete(item: Int) async throws {
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, any Error>) in
            state.withLock { state in
                if let problem = state.problem, state.discarded || !state.items[item].complete {
                    waiter.resume(throwing: problem)
                } else if state.items[item].complete {
                    waiter.resume()
                } else {
                    state.items[item].waiters.append(waiter)
                }
            }
        }
    }

    func receive(_ message: FileMessage) throws(FileProblem) {
        let result: Result<UInt64?, FileProblem> = state.withLock { state in
            // What still comes for a transfer that is over is thrown away.
            guard state.problem == nil else { return .success(nil) }
            do throws(FileProblem) {
                try apply(message, to: &state)
            } catch {
                end(&state, error)
                return .failure(error)
            }
            // The Host is done only with an `A` that comes after it has sent everything, so the last one goes even when
            // it says nothing new. Nothing is accepted after the message that completes the transfer.
            let complete = state.listed && state.items.allSatisfy(\.complete)
            guard complete || state.written - state.confirmed >= FileLimits.confirmEvery else { return .success(nil) }
            state.confirmed = state.written
            return .success(state.written)
        }
        if let bytes = try result.get() { send(.arrived(bytes: bytes), stream) }
    }

    func fail(_ problem: FileProblem) {
        state.withLock { if $0.problem == nil { end(&$0, problem) } }
    }

    func keep() {
        utimes(kept.path, nil)
    }

    func discard() {
        state.withLock { state in
            state.discarded = true
            end(&state, state.problem ?? FileProblem("The files were thrown away."))
            FileTransfers.throwAway(kept)
        }
    }

    func moveToDrop(items indices: [Int]) async throws -> [URL] {
        var moved = [URL?](repeating: nil, count: indices.count)
        var failure: (any Error)?
        // Each when it is complete: one that never is does not hold back the others.
        await withTaskGroup(of: (Int, Result<URL, any Error>).self) { group in
            for (position, item) in indices.enumerated() {
                group.addTask {
                    do {
                        try await self.complete(item: item)
                        return (position, .success(try self.move(item)))
                    } catch {
                        return (position, .failure(error))
                    }
                }
            }
            for await (position, result) in group {
                switch result {
                case .success(let url): moved[position] = url
                case .failure(let error): failure = failure ?? error
                }
            }
        }
        if let failure { throw failure }
        return moved.compactMap { $0 }
    }

    private func move(_ item: Int) throws(FileProblem) -> URL {
        moving.lock()
        defer { moving.unlock() }
        let (address, moved) = state.withLock { ($0.items[item].address, $0.items[item].moved) }
        if moved { return address }
        let entry = items[item]
        let target = try DropFolder.move(address, into: drop, named: entry.name, isFolder: entry.isFolder)
        state.withLock {
            $0.items[item].address = target
            $0.items[item].moved = true
        }
        return target
    }

    // MARK: - Under the lock

    private func apply(_ message: FileMessage, to state: inout State) throws(FileProblem) {
        switch message {
        case .entries(let entries):
            guard !state.listed else { throw Self.broken }
            for entry in entries {
                // Items come with the offer alone, and a folder before what it holds.
                guard let folder = state.nodes[entry.folder], folder.entry.isFolder else { throw Self.broken }
                try Self.add(entry, to: folder.item, depth: folder.depth + 1, name: entry.name, in: &state)
            }
            try Self.checkSpace(state, freeSpace(hidden))
        case .listed(_, _, let leftOut):
            guard !state.listed else { throw Self.broken }
            state.listed = true
            state.leftOut = leftOut
            for item in state.items.indices { try completeIfDone(item, &state) }
        case .data(let number, let offset, let piece):
            guard var node = state.nodes[number], !node.entry.isFolder, !node.done, offset == node.written,
                UInt64(piece.count) <= node.entry.size - node.written
            else { throw Self.broken }
            let descriptor = try Self.file(number, &state)
            var written = 0
            while written < piece.count {
                let count = piece.withUnsafeBytes { buffer in
                    pwrite(descriptor, buffer.baseAddress! + written, piece.count - written, off_t(offset) + off_t(written))
                }
                if count > 0 {
                    written += count
                } else if errno != EINTR {
                    throw Self.failure()
                }
            }
            node = state.nodes[number]!
            node.written += UInt64(piece.count)
            state.nodes[number] = node
            state.written += UInt64(piece.count)
        case .fileEnd(let number, let complete):
            guard let node = state.nodes[number], !node.entry.isFolder, !node.done else { throw Self.broken }
            guard complete else {
                throw FileProblem("A file could not be read on the host, or it changed meanwhile. Try again.")
            }
            guard node.written == node.entry.size else { throw Self.broken }
            let descriptor = try Self.file(number, &state)
            try Self.finish(descriptor, mode: node.entry.executable ? 0o755 : 0o644, modified: node.entry.modified)
            close(descriptor)
            state.file = nil
            state.nodes[number]!.done = true
            state.items[node.item].unfinished -= 1
            try completeIfDone(node.item, &state)
        default: break
        }
    }

    /// Gives the item its name once all of it is there.
    private func completeIfDone(_ item: Int, _ state: inout State) throws(FileProblem) {
        let entry = items[item]
        guard !state.items[item].complete, state.items[item].unfinished == 0, state.listed || !entry.isFolder else {
            return
        }
        // Only now: writing into a folder changes its time.
        for number in state.items[item].folders {
            let descriptor = try Self.directory(number, &state)
            try Self.finish(descriptor, mode: 0o755, modified: state.nodes[number]!.entry.modified)
        }
        let source = hidden.appendingPathComponent(state.nodes[entry.number]!.name)
        guard renamex_np(source.path, state.items[item].address.path, UInt32(RENAME_EXCL)) == 0 else {
            throw Self.failure()
        }
        state.items[item].complete = true
        state.items[item].waiters.forEach { $0.resume() }
        state.items[item].waiters = []
        if state.items.allSatisfy(\.complete) {
            Self.closeAll(&state)
            rmdir(hidden.path)
        }
    }

    /// The transfer is over: what is complete stays, the rest goes, and whoever waits for it hears why.
    private func end(_ state: inout State, _ problem: FileProblem) {
        state.problem = problem
        Self.closeAll(&state)
        FileTransfers.throwAway(hidden)
        for item in state.items.indices {
            state.items[item].waiters.forEach { $0.resume(throwing: problem) }
            state.items[item].waiters = []
        }
    }

    private static func add(
        _ entry: FileEntry, to item: Int, depth: Int, name: String, in state: inout State
    ) throws(FileProblem) {
        guard state.nodes.count < FileLimits.entries else {
            throw FileProblem("Too many files at once. Take \(FileLimits.entries) at most.")
        }
        guard entry.number != 0, state.nodes[entry.number] == nil, FileName.isValid(entry.name) else { throw broken }
        guard depth < depthLimit else { throw FileProblem("These folders are too deep. Move them in an archive.") }
        var node = Node(entry: entry, item: item, depth: depth, name: name)
        if entry.isFolder {
            let parent = try directory(entry.folder, &state)
            node.name = try claim(name, isFolder: true) { mkdirat(parent, $0, 0o700) }.name
            node.created = true
            state.items[item].folders.append(entry.number)
        } else {
            let (total, overflowed) = state.total.addingReportingOverflow(entry.size)
            guard !overflowed else { throw broken }
            state.total = total
            state.items[item].unfinished += 1
        }
        state.nodes[entry.number] = node
    }

    private static func checkSpace(_ state: State, _ free: Int64) throws(FileProblem) {
        guard free - FileLimits.keepFree >= Int64(clamping: state.total - state.written) else { throw full }
    }

    /// The open folder of an entry, 0 for the hidden one; it stays open until another is asked for.
    private static func directory(_ number: UInt32, _ state: inout State) throws(FileProblem) -> Int32 {
        if number == 0 { return state.hidden }
        if let last = state.folder, last.number == number { return last.descriptor }
        let node = state.nodes[number]!
        let parent = try directory(node.entry.folder, &state)
        let descriptor = openat(parent, node.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure() }
        if let last = state.folder { close(last.descriptor) }
        state.folder = (number, descriptor)
        return descriptor
    }

    /// The open file of an entry, made when it does not exist yet; it stays open until another is asked for.
    private static func file(_ number: UInt32, _ state: inout State) throws(FileProblem) -> Int32 {
        if let last = state.file {
            if last.number == number { return last.descriptor }
            close(last.descriptor)
            state.file = nil
        }
        var node = state.nodes[number]!
        let parent = try directory(node.entry.folder, &state)
        let descriptor: Int32
        if node.created {
            descriptor = openat(parent, node.name, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw failure() }
        } else {
            (node.name, descriptor) = try claim(node.name, isFolder: false) {
                openat(parent, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            }
            node.created = true
            state.nodes[number] = node
        }
        state.file = (number, descriptor)
        return descriptor
    }

    /// The first of `name`, `name 2`, … that `make` does not find taken, and what `make` returned for it.
    private static func claim(
        _ name: String, isFolder: Bool, _ make: (String) -> Int32
    ) throws(FileProblem) -> (name: String, result: Int32) {
        var number = 1
        while true {
            let candidate = FileName.numbered(name, number, isFolder: isFolder)
            let result = make(candidate)
            if result >= 0 { return (candidate, result) }
            guard errno == EEXIST else { throw failure() }
            number += 1
        }
    }

    private static func finish(_ descriptor: Int32, mode: mode_t, modified: Int64) throws(FileProblem) {
        let times = [FileTime.time(modified), FileTime.time(modified)]
        guard fchmod(descriptor, mode) == 0, futimens(descriptor, times) == 0 else { throw failure() }
    }

    private static func closeAll(_ state: inout State) {
        for descriptor in [state.file?.descriptor, state.folder?.descriptor, state.hidden] {
            if let descriptor, descriptor >= 0 { close(descriptor) }
        }
        state.file = nil
        state.folder = nil
        state.hidden = -1
    }

    private static let full = FileProblem("Not enough space on this Mac for these files. Free some and try again.")

    /// What `errno` says, without the name of anything.
    private static func failure() -> FileProblem {
        errno == ENOSPC ? full : FileProblem("Cannot save the files on this Mac: \(String(cString: strerror(errno))).")
    }
}

/// `~/Drop/from-host`.
private enum DropFolder {
    private static let failed = FileProblem("Cannot move the files to Drop. Check the space and the access of ~/Drop.")

    /// Moves `source` there under a free name; nothing half done ever has that name.
    static func move(_ source: URL, into folder: URL, named name: String, isFolder: Bool) throws(FileProblem) -> URL {
        let files = FileManager.default
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw failed
        }
        if let target = try rename(source, into: folder, named: name, isFolder: isFolder) { return target }
        // Drop is on another disk: the copy is made under a hidden name first.
        let copy = folder.appendingPathComponent(".diarchy-\(UUID().uuidString)", isDirectory: isFolder)
        defer { try? files.removeItem(at: copy) }
        do {
            try files.copyItem(at: source, to: copy)
        } catch {
            throw failed
        }
        guard let target = try rename(copy, into: folder, named: name, isFolder: isFolder) else { throw failed }
        try? files.removeItem(at: source)
        return target
    }

    /// Nil when `source` is on another disk.
    private static func rename(
        _ source: URL, into folder: URL, named name: String, isFolder: Bool
    ) throws(FileProblem) -> URL? {
        var number = 1
        while true {
            let target = folder.appendingPathComponent(
                FileName.numbered(name, number, isFolder: isFolder), isDirectory: isFolder)
            if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            switch errno {
            case EEXIST: number += 1
            case EXDEV: return nil
            case ENOTSUP:
                // A disk that cannot refuse to replace: look first.
                var info = stat()
                if lstat(target.path, &info) == 0 {
                    number += 1
                } else if Darwin.rename(source.path, target.path) == 0 {
                    return target
                } else {
                    throw failed
                }
            default: throw failed
            }
        }
    }
}
