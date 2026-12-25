import AppKit
import UniformTypeIdentifiers

extension NSPasteboard.PasteboardType {
    /// Marks a drag that Diarchy started, with the number of its transfer (section 6.4).
    static let diarchyDrag = NSPasteboard.PasteboardType("dev.sebastiangmz.diarchy.drag")
}

/// A drag that goes on on this Mac (section 6.3): a panel under the pointer, a posted press, and a dragging session.
@MainActor
final class ArrivalDrag: NSObject, NSDraggingSource {
    /// One thing on the pointer.
    struct Item {
        var name: String
        var isFolder: Bool
        /// Where it is, or will be once it has arrived.
        var url: URL
        /// Returns once all of it is there; `nil` for a file of this Mac.
        var arrives: (@Sendable () async throws -> Void)?
    }

    let stream: UInt32
    /// Just before the drag is made of the items: what has arrived then has its address in it.
    var onPrepare: () -> Void = {}
    var onBegan: () -> Void = {}
    /// In the coordinates of the screens.
    var onMoved: (NSPoint) -> Void = { _ in }
    var onEnded: (_ taken: Bool) -> Void = { _ in }
    /// The session never began.
    var onFailed: () -> Void = {}
    /// A program asked for a file through its promise.
    var onAsked: @MainActor @Sendable () -> Void = {}

    private let items: [Item]
    private let pointer: EdgePointer
    private var panel: NSPanel?
    private var starting: Task<Void, Never>?
    private var pressed = false
    private var began = false

    init(stream: UInt32, items: [Item], pointer: EdgePointer) {
        self.stream = stream
        self.items = items
        self.pointer = pointer
    }

    func start() {
        // Wide enough for a hand that is moving while the window server learns of the panel.
        let size: CGFloat = 160
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: size, height: size), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        // Above the edge, which may lie under the pointer.
        panel.level = NSWindow.Level(NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = false
        let view = PressView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        view.drag = self
        panel.contentView = view
        self.panel = panel
        starting = Task { [weak self] in await self?.pressOnThePanel() }
    }

    /// From now on the programs under the pointer get the drag. Until then the panel, which takes nothing, is in their
    /// way: files let go at the edge are not meant for the window that happens to lie there.
    func uncover() { panel?.orderOut(nil) }

    /// Before the session began: nothing was dragged, and the press is taken back.
    func cancel() {
        guard !began else { return }
        starting?.cancel()
        if pressed { pointer.release() }
        pressed = false
        panel?.orderOut(nil)
        panel = nil
    }

    private func pressOnThePanel() async {
        // 0.3 s in all.
        for _ in 0..<20 {
            guard let panel else { return }
            let mouse = NSEvent.mouseLocation
            panel.setFrameOrigin(NSPoint(x: mouse.x - panel.frame.width / 2, y: mouse.y - panel.frame.height / 2))
            panel.orderFrontRegardless()
            // The window server needs a moment to know of the window.
            try? await Task.sleep(for: .milliseconds(15))
            guard !Task.isCancelled else { return }
            // Only ever press on this panel: a press on another window would do something there. The hand may be moving,
            // so it is the same place that is looked at and pressed.
            let place = NSEvent.mouseLocation
            if NSWindow.windowNumber(at: place, belowWindowWithWindowNumber: 0) == panel.windowNumber {
                pressed = true
                pointer.press(at: place)
                break
            }
        }
        if pressed { try? await Task.sleep(for: .milliseconds(500)) }
        guard !Task.isCancelled, !began else { return }
        cancel()
        onFailed()
    }

    fileprivate func mouseDown(with event: NSEvent, in view: NSView) {
        guard pressed, !began else { return }
        began = true
        starting?.cancel()
        let at = view.convert(event.locationInWindow, from: nil)
        onPrepare()
        let dragged = items.enumerated().map { index, item in
            let dragging = NSDraggingItem(pasteboardWriter: writer(for: item))
            // Only the first few are seen under each other.
            let offset = CGFloat(min(index, 3)) * 4
            dragging.setDraggingFrame(
                NSRect(x: at.x - 24 + offset, y: at.y - 24 - offset, width: 48, height: 48), contents: icon(of: item))
            return dragging
        }
        let session = view.beginDraggingSession(with: dragged, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
        onBegan()
    }

    private func writer(for item: Item) -> NSPasteboardWriting {
        guard let arrives = item.arrives else {
            let pasteboard = NSPasteboardItem()
            pasteboard.setString(item.url.absoluteString, forType: .fileURL)
            pasteboard.setString(String(stream), forType: .diarchyDrag)
            return pasteboard
        }
        // Not through `self`, which can be gone by then: Finder asks in the last milliseconds of the drag.
        let delegate = PromiseWriter(name: item.name, url: item.url, arrives: arrives, asked: onAsked)
        let promise = ArrivalPromise(fileType: type(of: item).identifier, delegate: delegate)
        promise.userInfo = delegate
        promise.address = item.url
        promise.stream = stream
        return promise
    }

    private func type(of item: Item) -> UTType {
        if item.isFolder { return .folder }
        return UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data
    }

    private func icon(of item: Item) -> NSImage {
        item.arrives == nil ? NSWorkspace.shared.icon(forFile: item.url.path) : NSWorkspace.shared.icon(for: type(of: item))
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // It is always a copy.
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) { onMoved(screenPoint) }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) { onMoved(screenPoint) }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        panel?.orderOut(nil)
        panel = nil
        onEnded(!operation.isEmpty)
    }
}

private final class PressView: NSView {
    weak var drag: ArrivalDrag?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { drag?.mouseDown(with: event, in: self) }
}

/// A file promise that has the address of the arriving copy too: Finder takes the promise, other programs the address.
private final class ArrivalPromise: NSFilePromiseProvider {
    var address = URL(fileURLWithPath: "/")
    var stream: UInt32 = 0

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [.fileURL, .diarchyDrag] + super.writableTypes(for: pasteboard)
    }

    override func writingOptions(
        forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard
    ) -> NSPasteboard.WritingOptions {
        // At once: asked for later, a browser gets no file at all.
        type == .fileURL || type == .diarchyDrag ? [] : super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        switch type {
        case .fileURL: (address as NSURL).pasteboardPropertyList(forType: type)
        case .diarchyDrag: String(stream)
        default: super.pasteboardPropertyList(forType: type)
        }
    }
}

/// AppKit's completion handler, which may be called on any thread but is not marked so.
private struct PromiseCompletion: @unchecked Sendable {
    let call: (Error?) -> Void
}

/// Writes a promised file where the program wants it, once it has arrived.
private final class PromiseWriter: NSObject, NSFilePromiseProviderDelegate, Sendable {
    private static let queue = OperationQueue()

    private let name: String
    private let url: URL
    private let arrives: @Sendable () async throws -> Void
    private let asked: @MainActor @Sendable () -> Void

    init(
        name: String, url: URL, arrives: @escaping @Sendable () async throws -> Void,
        asked: @escaping @MainActor @Sendable () -> Void
    ) {
        self.name = name
        self.url = url
        self.arrives = arrives
        self.asked = asked
    }

    // AppKit's header puts the first two on the main actor, and it calls them from a thread of its own all the same.
    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        name
    }

    nonisolated func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    nonisolated func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo destination: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let done = PromiseCompletion(call: completionHandler)
        Task { [url, arrives, asked] in
            await asked()
            do {
                try await arrives()
                try FileManager.default.copyItem(at: url, to: destination)
                done.call(nil)
            } catch {
                done.call(error)
            }
        }
    }
}
