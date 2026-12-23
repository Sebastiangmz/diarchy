import CoreGraphics
import Foundation

// The real implementations of the three main-actor protocols are `@Observable`, so SwiftUI follows their properties.

/// The connection to the Host's windows, as the user should see it.
public enum HostSessionState: Equatable, Sendable {
    case connecting
    case ready
    /// Connected, but the Host's screen is locked: nothing can be passed.
    case locked
    /// Streaming runs, or the feature is switched off.
    case suspended
    /// The reason is shown to the user.
    case unavailable(String)
}

/// A request that the Host refused, or that could not be asked. `message` is shown to the user.
public struct HostRequestError: Error, Equatable, Sendable {
    /// Section 5 of the spec, plus `disconnected` and `timeout`.
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public struct WindowPicture: Equatable, Sendable {
    public var jpeg: Data
    /// Pixels.
    public var width: Int
    public var height: Int

    public init(jpeg: Data, width: Int, height: Int) {
        self.jpeg = jpeg
        self.width = width
        self.height = height
    }
}

/// What the Host reports about windows without being asked.
public enum HostWindowEvent: Equatable, Sendable {
    /// A new window appeared on the canvas and is already placed there.
    case opened(HostWindow, Placement, parent: String?)
    case gone(address: String, moved: Bool)
    /// The user asked for this window with the Host's shortcut.
    case sendRequested(address: String)
}

/// The control channel, seen from the views. `LiveHostSession` is the real one.
@MainActor
public protocol HostSession: AnyObject {
    var state: HostSessionState { get }
    /// Every window of the Host, taken ones included. Empty while there is no connection.
    var windows: [HostWindow] { get }
    /// The last picture of each window, by address.
    var pictures: [String: WindowPicture] { get }
    /// The streams of windows in both directions.
    var media: any MediaChannel { get }

    /// Each call returns a stream of its own, which ends with the session.
    func events() -> AsyncStream<HostWindowEvent>

    func take(_ address: String, width: Int, height: Int, scale: Int) async throws(HostRequestError) -> Placement
    func resize(_ address: String, width: Int, height: Int, scale: Int) async throws(HostRequestError) -> Placement
    func give(_ address: String) async throws(HostRequestError)
    /// Focus the window on the Host's own screen.
    func jump(to address: String) async throws(HostRequestError)
    /// Fills `pictures`; `nil` asks for all windows.
    func refreshPictures(of addresses: [String]?, width: Int) async throws(HostRequestError)
    /// A PNG of the application's icon; `nil` when the Host has none.
    func icon(for applicationClass: String, size: Int) async -> Data?
}

/// The media channel. Messages of a stream arrive in order, on a queue of the channel and never on the main thread.
public protocol MediaChannel: Sendable {
    /// Changes each time a new connection is up. A stream lives only as long as its connection.
    var generation: Int { get }
    /// The time since the last bytes from the Host. Zero without a connection, whose streams are over anyway.
    var silence: Duration { get }
    /// A new stream. `receive` gets its messages; the last one is always `.close`, also when the connection is lost
    /// (reason `disconnected`).
    func open(_ receive: @escaping @Sendable (MediaMessage) -> Void) -> UInt32
    /// Never blocks and keeps the order. Does nothing for a stream that is over.
    func send(_ message: MediaMessage, on stream: UInt32)
    /// Sends `.close` and forgets the stream; `receive` is not called any more.
    func close(_ stream: UInt32, reason: String)
}

/// A window of the Mac.
public struct MacWindow: Equatable, Identifiable, Sendable {
    public var id: CGWindowID
    public var pid: pid_t
    public var app: String
    public var bundleID: String
    /// Empty without the Screen Recording permission.
    public var title: String
    /// Points, origin at the top left of the main screen.
    public var frame: CGRect
    public var terminal: Bool
    /// The Host shows it.
    public var sent: Bool

    public init(
        id: CGWindowID, pid: pid_t, app: String, bundleID: String, title: String, frame: CGRect, terminal: Bool, sent: Bool
    ) {
        self.id = id
        self.pid = pid
        self.app = app
        self.bundleID = bundleID
        self.title = title
        self.frame = frame
        self.terminal = terminal
        self.sent = sent
    }
}

/// The Mac's own windows: the list, their pictures, and sending them to the Host. `LiveMacWindows` is the real one.
@MainActor
public protocol MacWindowSource: AnyObject {
    /// In front first. Without windows of Diarchy itself.
    var windows: [MacWindow] { get }
    /// `CGImage` of each window, by identifier. Empty without the Screen Recording permission.
    var pictures: [CGWindowID: CGImage] { get }
    var canRecordScreen: Bool { get }
    var canControl: Bool { get }

    func refresh(pictureWidth: Int) async
    func activate(_ id: CGWindowID)
    /// Shows the window on the Host until `stopSending`, until it closes, or until the Host closes it.
    func send(_ id: CGWindowID) async throws(HostRequestError)
    func stopSending(_ id: CGWindowID)
}

/// Host windows on the Mac. `HostWindowCoordinator` is the real one.
@MainActor
public protocol HostWindowPresenter: AnyObject {
    /// Addresses of the Host windows that are open on the Mac.
    var presented: [String] { get }
    func bringToMac(_ window: HostWindow)
    func giveBack(_ address: String)
    func giveBackAll() async
    /// Activates the Mac window that shows it.
    func focus(_ address: String)
}
