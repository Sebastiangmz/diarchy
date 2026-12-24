import DiarchyCore
import Foundation

// Contracts between the parts that drag files on the Mac. Section numbers are those of
// docs/superpowers/specs/2026-12-23-file-drag-design.md.

/// One file or folder of a transfer: an entry record of section 5.
public struct FileEntry: Equatable, Sendable {
    /// From 1, once per transfer.
    public var number: UInt32
    /// The folder that holds it; 0 for an item.
    public var folder: UInt32
    public var isFolder: Bool
    public var executable: Bool
    public var size: UInt64
    /// Nanoseconds since the epoch.
    public var modified: Int64
    public var name: String

    public init(
        number: UInt32, folder: UInt32, isFolder: Bool, executable: Bool, size: UInt64, modified: Int64, name: String
    ) {
        self.number = number
        self.folder = folder
        self.isFolder = isFolder
        self.executable = executable
        self.size = size
        self.modified = modified
        self.name = name
    }
}

public enum FileOfferMode: UInt8, Sendable { case carry = 0, folder = 1 }

public enum FileResult: UInt8, Sendable { case dropped = 0, cancelled = 1, inDrop = 2, failed = 3 }

/// What hangs on the pointer on the Host: BGRA, premultiplied.
public struct DragPicture: Equatable, Sendable {
    public var width: UInt16
    public var height: UInt16
    public var scale: UInt8
    public var pixels: Data

    public init(width: UInt16, height: UInt16, scale: UInt8, pixels: Data) {
        self.width = width
        self.height = height
        self.scale = scale
        self.pixels = pixels
    }
}

/// A message of the files channel, section 5. `FileMessage.swift` turns it into a `WireFrame` and back.
public enum FileMessage: Equatable, Sendable {
    case hello(protocol: UInt16, version: String)
    case ping(token: UInt64)
    case pong(token: UInt64)
    /// `hostEdge`: the side of the Host's screen where the Mac is, so the opposite of `KVMSide`.
    case settings(hostEdge: KVMSide, carry: Bool)
    case hand(down: Bool)
    case offer(FileOfferMode, [FileEntry])
    case picture(DragPicture)
    case taken
    case entries([FileEntry])
    case listed(entries: UInt32, bytes: UInt64, leftOut: UInt32)
    case data(entry: UInt32, offset: UInt64, Data)
    case fileEnd(entry: UInt32, complete: Bool)
    case arrived(bytes: UInt64)
    case back
    case result(FileResult, reason: String)
    case stop(reason: String)

    public static let protocolVersion: UInt16 = 1
}

public enum FileLimits {
    public static let payload = 1 << 20
    public static let piece = 64 << 10
    public static let window: UInt64 = 2 << 20
    public static let confirmEvery: UInt64 = 256 << 10
    public static let items = 1000
    public static let entries = 100_000
    public static let keepFree: Int64 = 512 << 20
    public static let keepFor: Duration = .seconds(24 * 3600)
}

/// Why a transfer cannot go on, for the user.
public struct FileProblem: Error, Equatable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

public struct FileProgress: Equatable, Sendable {
    public var done: UInt64
    /// `nil` until the list is complete.
    public var total: UInt64?

    public init(done: UInt64, total: UInt64?) {
        self.done = done
        self.total = total
    }
}

/// The connection to the file service of the Host. It connects again by itself. Its callbacks come on the main actor, in
/// the order of arrival.
@MainActor
public protocol FileChannel: AnyObject {
    var state: FileChannelState { get }
    var onState: ((FileChannelState) -> Void)? { get set }
    /// Everything but greeting and pings. When the connection ends, `onState` tells it; transfers do not survive it.
    var onMessage: ((FileMessage, UInt32) -> Void)? { get set }
    /// An unused odd number.
    func newStream() -> UInt32
    /// For messages that the hand waits for. Thrown away without a connection.
    func send(_ message: FileMessage, on stream: UInt32)
    /// The same from any thread: how files send their data.
    nonisolated var sender: @Sendable (FileMessage, UInt32) -> Void { get }
    func start()
    func stop()
}

public enum FileChannelState: Equatable, Sendable {
    case stopped
    case connecting
    case ready
    /// The reason, for the user.
    case unavailable(String)
}

/// Files of this Mac on their way to the Host. It reads them in its own queue, for as long as it lives, and holds the
/// access that the drop gave.
public protocol FileSending: AnyObject, Sendable {
    var progress: FileProgress { get }
    /// The originals, to give them back to a drag.
    var originals: [URL] { get }
    /// An `arrived` of the sink.
    func arrived(bytes: UInt64)
    func stop()
}

/// Files of the Host that arrive on this Mac.
public protocol FileArriving: AnyObject, Sendable {
    var items: [FileEntry] { get }
    var progress: FileProgress { get }
    var leftOut: UInt32 { get }
    /// Where each item is once it is complete; nothing is there before. In the order of `items`.
    var addresses: [URL] { get }
    /// `item` is an index into `items`, here and below.
    func isComplete(item: Int) -> Bool
    /// Returns when the item is complete. Throws a `FileProblem` when the transfer fails or is thrown away.
    func complete(item: Int) async throws
    /// `entries`, `listed`, `data` and `fileEnd`, in order. Confirms with `arrived` by itself. After it threw, the transfer
    /// is over and whoever waits was told.
    func receive(_ message: FileMessage) throws(FileProblem)
    /// The connection is gone, or the Host stopped it. What is complete stays.
    func fail(_ problem: FileProblem)
    /// Moves items to `~/Drop/from-host` under free names, each when it is complete. Returns where they are.
    func moveToDrop(items: [Int]) async throws -> [URL]
    /// Dropped: stays for `FileLimits.keepFor`.
    func keep()
    /// Goes now.
    func discard()
}

/// Makes the two above; `FileTransfers.swift` has the real one, tests have their own.
public protocol FileTransferMaker: Sendable {
    /// Sends `offer` at once and goes on in the background. Throws when nothing of it can be sent. A transfer that cannot go
    /// on later (too many entries) ends itself with a `stop` through `send`, whose reason is for the user.
    func send(
        _ urls: [URL], mode: FileOfferMode, on stream: UInt32, through send: @escaping @Sendable (FileMessage, UInt32) -> Void
    ) throws(FileProblem) -> any FileSending
    func receive(
        _ items: [FileEntry], on stream: UInt32, through send: @escaping @Sendable (FileMessage, UInt32) -> Void
    ) throws(FileProblem) -> any FileArriving
}

// MARK: - The decisions of section 6

/// What happens around the hand. `FileDragJudge` answers each with what to do, and never looks at the screen or the clock.
public enum FileDragEvent: Equatable, Sendable {
    /// KVM, the permission to control the Mac and the channel, whenever one changes.
    case conditions(kvm: Bool, canControl: Bool, connected: Bool)
    /// A drag that has files began or ended on the Mac. `own`: the transfer it belongs to, when Diarchy started it.
    case macDrag(began: Bool, own: UInt32?)
    /// That drag hangs on the edge of the Mac, or left it.
    case atEdge(Bool)
    /// It was let go on the edge, by the hand or by `postRelease`, and gave its files.
    case droppedAtEdge
    /// The real left button.
    case handDown(onHost: Bool)
    case handUp
    /// A movement reached the Mac while it was asked for with `watchPointer`.
    case pointerOnMac
    case timer(FileDragTimer)
    case message(FileDragMessage, stream: UInt32)
    /// The drag that `startDrag` began is over. `taken`: a program took it; `askedForFiles`: through the promise;
    /// `justBegun`: less than 1 s after it began.
    case dragEnded(stream: UInt32, taken: Bool, askedForFiles: Bool, justBegun: Bool = false)
    case arrivalComplete(stream: UInt32)
}

/// The messages that decide something; data and lists go past the judge.
public enum FileDragMessage: Equatable, Sendable {
    case offer(FileOfferMode)
    case taken
    case back
    case result(FileResult)
    case stop
}

public enum FileDragTimer: Hashable, Sendable {
    /// 500 ms after crossing to the Host: the pointer should be gone from the Mac.
    case crossing
    /// 1 s after pushing towards the Mac.
    case returning
}

public enum FileDragAction: Equatable, Sendable {
    case tellSettings(carry: Bool)
    case tellHand(down: Bool)
    case showEdge
    case hideEdge
    /// Posts a marked `leftMouseUp`.
    case postRelease
    /// One movement outward at the Mac's edge.
    case crossToHost
    /// Movements towards the Mac, until the pointer is back or `stopPushing`.
    case pushToMac
    case stopPushing
    case watchPointer(Bool)
    case start(FileDragTimer)
    case cancel(FileDragTimer)
    /// The files of the drop at the edge, as a new transfer.
    case offer(FileOfferMode)
    /// The same files again, for the `Drop` folder, after a carry that did not get over.
    case offerAgainToFolder(stream: UInt32)
    /// Accepts the transfer that the Host offered.
    case receive(stream: UInt32)
    /// Panel under the pointer, press, drag. `originals`: a drag that is back, with the Mac's own files.
    case startDrag(stream: UInt32, originals: Bool)
    case tellBack(stream: UInt32)
    case tellResult(stream: UInt32, FileResult)
    case tellStop(stream: UInt32)
    /// To `~/Drop/from-host`, with a notice.
    case moveToDrop(stream: UInt32)
    case keep(stream: UInt32)
    case discard(stream: UInt32)
}
