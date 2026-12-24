import Foundation
import os

/// Files of this Mac on their way to the Host, section 5: `O` at once, then, in a queue of its own, what is inside the
/// folders (`E`, `Y`) and the data (`D`, `F`), never more than the window ahead of what the Host confirmed.
final class FileReading: FileSending {
    fileprivate struct Source: Sendable {
        var entry: FileEntry
        /// The folder that holds it, as an index into the sources; nil for an item.
        var folder: Int?
        /// The name as this disk has it, which may not be composed; for an item, its whole path.
        var path: String
    }

    private struct Window {
        var sent: UInt64 = 0
        var confirmed: UInt64 = 0
        var total: UInt64?
        var stopped = false
    }

    /// Entries in one `E`, few enough to stay below the payload limit with the longest names.
    private static let batch = 1000

    let originals: [URL]
    /// Those of `originals` whose access has to be given back.
    private let accessed: [URL]
    private let window = OSAllocatedUnfairLock(initialState: Window())
    /// Signalled when the window may have room, or the reading stops.
    private let room = DispatchSemaphore(value: 0)
    private let queue = DispatchQueue(label: "dev.sebastiangmz.diarchy.windows.files.read", qos: .userInitiated)
    /// The entries that one transfer takes.
    private let limit: Int

    init(
        _ urls: [URL], mode: FileOfferMode, on stream: UInt32, limit: Int = FileLimits.entries,
        through send: @escaping @Sendable (FileMessage, UInt32) -> Void
    ) throws(FileProblem) {
        self.limit = limit
        guard urls.count <= FileLimits.items else {
            throw FileProblem("Too many items at once. Take \(FileLimits.items) at most.")
        }
        let accessed = urls.filter { $0.startAccessingSecurityScopedResource() }
        var items: [Source] = []
        var leftOut: UInt32 = 0
        for url in urls {
            // A drag may name a file by its identity instead of its path.
            let file = (url as NSURL).filePathURL ?? url
            var info = stat()
            if file.isFileURL, lstat(file.path, &info) == 0,
                let entry = Self.entry(number: UInt32(items.count + 1), folder: 0, name: file.lastPathComponent, info)
            {
                items.append(Source(entry: entry, folder: nil, path: file.path))
            } else {
                leftOut += 1
            }
        }
        guard !items.isEmpty else {
            accessed.forEach { $0.stopAccessingSecurityScopedResource() }
            throw FileProblem("Nothing here can be sent. Drag files or folders.")
        }
        originals = urls
        self.accessed = accessed
        send(.offer(mode, items.map(\.entry)), stream)
        queue.async { [items, leftOut] in self.read(items, leftOut: leftOut, on: stream, send) }
    }

    deinit { accessed.forEach { $0.stopAccessingSecurityScopedResource() } }

    var progress: FileProgress {
        window.withLock { FileProgress(done: $0.confirmed, total: $0.total) }
    }

    func arrived(bytes: UInt64) {
        window.withLock { $0.confirmed = max($0.confirmed, min(bytes, $0.sent)) }
        room.signal()
    }

    func stop() {
        window.withLock { $0.stopped = true }
        room.signal()
    }

    private var isStopped: Bool { window.withLock { $0.stopped } }

    /// The entry for what `lstat` found, or nil for what is left out: links, sockets, devices and names that are too long.
    fileprivate static func entry(number: UInt32, folder: UInt32, name: String, _ info: stat) -> FileEntry? {
        let kind = info.st_mode & S_IFMT
        let name = name.precomposedStringWithCanonicalMapping
        guard kind == S_IFDIR || kind == S_IFREG, FileName.isValid(name) else { return nil }
        let isFolder = kind == S_IFDIR
        return FileEntry(
            number: number, folder: folder, isFolder: isFolder, executable: !isFolder && info.st_mode & 0o111 != 0,
            size: isFolder ? 0 : UInt64(max(info.st_size, 0)), modified: FileTime.nanoseconds(info.st_mtimespec),
            name: name)
    }

    private func read(
        _ items: [Source], leftOut: UInt32, on stream: UInt32, _ send: @Sendable (FileMessage, UInt32) -> Void
    ) {
        let folders = OpenFolders(sources: items)
        var leftOut = leftOut
        var batch: [FileEntry] = []
        // The sources grow while folders are listed, so what a folder holds comes after it.
        var index = 0
        while index < folders.sources.count {
            if isStopped { return }
            if folders.sources[index].entry.isFolder {
                let held = folders.list(index) { leftOut += 1 }
                for source in held {
                    folders.sources.append(source)
                    batch.append(source.entry)
                    if batch.count == Self.batch {
                        send(.entries(batch), stream)
                        batch = []
                    }
                }
                guard folders.sources.count <= limit else {
                    send(.stop(reason: "Too many files at once. Take \(limit) at most."), stream)
                    return
                }
            }
            index += 1
        }
        if !batch.isEmpty { send(.entries(batch), stream) }
        let sources = folders.sources
        let bytes = sources.reduce(0) { $0 + $1.entry.size }
        window.withLock { $0.total = bytes }
        send(.listed(entries: UInt32(sources.count), bytes: bytes, leftOut: leftOut), stream)

        let files = sources.indices.filter { !sources[$0].entry.isFolder }
        // The empty ones first: when the Host has confirmed the last byte, nothing is left to send.
        for index in files.filter({ sources[$0].entry.size == 0 }) + files.filter({ sources[$0].entry.size > 0 }) {
            if isStopped { return }
            let entry = sources[index].entry
            // Not blocking for the open alone: a pipe may have taken the file's place.
            let descriptor = folders.open(index, flags: O_RDONLY | O_NONBLOCK)
            if descriptor >= 0 { _ = fcntl(descriptor, F_SETFL, 0) }
            let complete = descriptor >= 0 ? sendData(of: entry, from: descriptor, on: stream, send) : false
            if descriptor >= 0 { close(descriptor) }
            guard let complete else { return }
            send(.fileEnd(entry: entry.number, complete: complete), stream)
        }
    }

    /// Sends what the list said the file holds. False when it could not be read or is not what was listed, nil when stopped.
    private func sendData(
        of entry: FileEntry, from descriptor: Int32, on stream: UInt32, _ send: @Sendable (FileMessage, UInt32) -> Void
    ) -> Bool? {
        func unchanged() -> Bool {
            var info = stat()
            return fstat(descriptor, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && UInt64(info.st_size) == entry.size
                && FileTime.nanoseconds(info.st_mtimespec) == entry.modified
        }
        guard unchanged() else { return false }
        var offset: UInt64 = 0
        while offset < entry.size {
            let size = Int(min(UInt64(FileLimits.piece), entry.size - offset))
            guard waitForRoom(size) else { return nil }
            let complete: Bool = autoreleasepool {
                var piece = Data(count: size)
                let filled = piece.withUnsafeMutableBytes { buffer in
                    var filled = 0
                    while filled < size {
                        let count = Darwin.read(descriptor, buffer.baseAddress! + filled, size - filled)
                        if count > 0 {
                            filled += count
                        } else if count == 0 || errno != EINTR {
                            break
                        }
                    }
                    return filled
                }
                guard filled == size else { return false }
                window.withLock { $0.sent += UInt64(size) }
                send(.data(entry: entry.number, offset: offset, piece), stream)
                return true
            }
            guard complete else { return false }
            offset += UInt64(size)
        }
        return unchanged()
    }

    /// Returns when `size` more bytes may be on the way; false when stopped.
    private func waitForRoom(_ size: Int) -> Bool {
        while true {
            let (stopped, fits) = window.withLock { ($0.stopped, $0.sent + UInt64(size) <= $0.confirmed + FileLimits.window) }
            if stopped { return false }
            if fits { return true }
            room.wait()
        }
    }
}

/// Opens what is below the items one name at a time, so that no link below them is followed and no path is too long.
private final class OpenFolders {
    var sources: [FileReading.Source]
    /// The folder opened last: the files of one follow each other.
    private var last: (index: Int, descriptor: Int32)?

    init(sources: [FileReading.Source]) {
        self.sources = sources
    }

    deinit {
        if let last { close(last.descriptor) }
    }

    /// A descriptor of the source for the caller to close; negative when it cannot be opened.
    func open(_ index: Int, flags: Int32) -> Int32 {
        let source = sources[index]
        let flags = flags | O_NOFOLLOW | O_CLOEXEC
        guard let folder = source.folder else { return Darwin.open(source.path, flags) }
        if last?.index != folder {
            let descriptor = open(folder, flags: O_RDONLY | O_DIRECTORY)
            guard descriptor >= 0 else { return descriptor }
            if let last { close(last.descriptor) }
            last = (folder, descriptor)
        }
        return openat(last!.descriptor, source.path, flags)
    }

    /// What the folder holds that can be sent, numbered after the sources; `leftOut` hears of the rest.
    func list(_ index: Int, leftOut: () -> Void) -> [FileReading.Source] {
        let descriptor = open(index, flags: O_RDONLY | O_DIRECTORY)
        guard descriptor >= 0, let listing = fdopendir(descriptor) else {
            if descriptor >= 0 { close(descriptor) }
            leftOut()
            return []
        }
        defer { closedir(listing) }
        var held: [FileReading.Source] = []
        while let next = readdir(listing) {
            let bytes = withUnsafeBytes(of: next.pointee.d_name) { Array($0.prefix(Int(next.pointee.d_namlen))) }
            let name = String(decoding: bytes, as: UTF8.self)
            if name == "." || name == ".." { continue }
            var info = stat()
            // Decoding replaces what is not UTF-8, so the bytes differ then.
            if name.utf8.elementsEqual(bytes), fstatat(dirfd(listing), name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                let entry = FileReading.entry(
                    number: UInt32(sources.count + held.count + 1), folder: sources[index].entry.number, name: name, info)
            {
                held.append(FileReading.Source(entry: entry, folder: index, path: name))
            } else {
                leftOut()
            }
        }
        return held
    }
}

/// Modification times as they travel: nanoseconds since the epoch.
enum FileTime {
    private static let second: Int64 = 1_000_000_000

    /// A time too far to count is the farthest one that can be.
    static func nanoseconds(_ time: timespec) -> Int64 {
        let (seconds, overflowed) = Int64(time.tv_sec).multipliedReportingOverflow(by: second)
        let (total, over) = seconds.addingReportingOverflow(Int64(time.tv_nsec))
        return overflowed || over ? (time.tv_sec < 0 ? .min : .max) : total
    }

    static func time(_ nanoseconds: Int64) -> timespec {
        var (seconds, rest) = nanoseconds.quotientAndRemainder(dividingBy: second)
        if rest < 0 {
            seconds -= 1
            rest += second
        }
        return timespec(tv_sec: Int(seconds), tv_nsec: Int(rest))
    }
}
