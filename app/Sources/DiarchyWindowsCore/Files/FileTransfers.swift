import Foundation

/// Makes the two ends of a transfer on this Mac, and keeps the folder of what arrived: a transfer stays there for
/// `FileLimits.keepFor`, section 8.
public final class FileTransfers: FileTransferMaker {
    private static let sweepEvery: Duration = .seconds(3600)
    /// Where what was thrown away is deleted, one tree after the other.
    static let trash = DispatchQueue(label: "dev.sebastiangmz.diarchy.windows.files.trash", qos: .utility)

    private let cache: URL
    private let drop: URL
    private let freeSpace: @Sendable (URL) -> Int64
    private let sweeping: Task<Void, Never>

    /// In `~/Library/Caches`, with `~/Drop/from-host` for what goes to the Drop folder.
    public convenience init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.init(
            cache: home.appendingPathComponent("Library/Caches/dev.sebastiangmz.diarchy/files", isDirectory: true),
            drop: home.appendingPathComponent("Drop/from-host", isDirectory: true))
    }

    init(cache: URL, drop: URL, freeSpace: @escaping @Sendable (URL) -> Int64 = { FileTransfers.freeSpace(at: $0) }) {
        self.cache = cache
        self.drop = drop
        self.freeSpace = freeSpace
        Self.sweep(cache, atStart: true)
        sweeping = Task.detached(priority: .background) {
            while (try? await Task.sleep(for: Self.sweepEvery)) != nil { Self.sweep(cache, atStart: false) }
        }
    }

    deinit { sweeping.cancel() }

    public func send(
        _ urls: [URL], mode: FileOfferMode, on stream: UInt32, through send: @escaping @Sendable (FileMessage, UInt32) -> Void
    ) throws(FileProblem) -> any FileSending {
        try FileReading(urls, mode: mode, on: stream, through: send)
    }

    public func receive(
        _ items: [FileEntry], on stream: UInt32, through send: @escaping @Sendable (FileMessage, UInt32) -> Void
    ) throws(FileProblem) -> any FileArriving {
        try FileWriting(items, on: stream, cache: cache, drop: drop, freeSpace: freeSpace, through: send)
    }

    /// How the hidden folders of this run start, which hold what has not arrived yet.
    static let ownPrefix = ".\(getpid())-"

    /// Removes what is older than a transfer may get, and at the start what an earlier run left half done, which nobody
    /// will finish.
    static func sweep(_ cache: URL, atStart: Bool) {
        let files = FileManager.default
        let oldest = Date(timeIntervalSinceNow: -TimeInterval(FileLimits.keepFor.components.seconds))
        for name in (try? files.contentsOfDirectory(atPath: cache.path)) ?? [] {
            let folder = cache.appendingPathComponent(name)
            let changed = (try? files.attributesOfItem(atPath: folder.path))?[.modificationDate] as? Date
            let abandoned = atStart && name.hasPrefix(".") && !name.hasPrefix(ownPrefix)
            if abandoned || changed.map({ $0 < oldest }) == true { throwAway(folder) }
        }
    }

    /// Gets `folder` out of the way at once and deletes it later: thousands of files take long, and the caller may be
    /// the main thread in the middle of a drag. Under a hidden name of this run, so that what a crash leaves goes with
    /// the next start.
    static func throwAway(_ folder: URL) {
        let hidden = folder.deletingLastPathComponent()
            .appendingPathComponent(ownPrefix + UUID().uuidString, isDirectory: true)
        let doomed = rename(folder.path, hidden.path) == 0 ? hidden : folder
        trash.async { try? FileManager.default.removeItem(at: doomed) }
    }

    static func freeSpace(at folder: URL) -> Int64 {
        var disk = statvfs()
        // Unknown: writing tells when the disk is full.
        guard statvfs(folder.path, &disk) == 0 else { return .max }
        return Int64(clamping: UInt64(disk.f_bavail) * UInt64(disk.f_frsize))
    }
}
