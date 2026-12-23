import AppKit
import DiarchyWindowsCore

extension NSRect {
    /// Not larger than `area`, and moved inside it.
    func fitted(into area: NSRect) -> NSRect {
        let size = NSSize(width: min(width, area.width), height: min(height, area.height))
        return NSRect(
            x: max(area.minX, min(minX, area.maxX - size.width)), y: max(area.minY, min(minY, area.maxY - size.height)),
            width: size.width, height: size.height)
    }
}

/// One Host window on the Mac: the `NSWindow`, its stream, and the requests to the Host. What happens when is decided by
/// `HostWindowState`; this does it.
@MainActor
final class HostWindowController: NSObject, NSWindowDelegate {
    let address: String
    let window: NSWindow
    private let view: HostVideoView
    private let session: any HostSession
    private var state: HostWindowState
    private var stream: (number: UInt32, channel: any MediaChannel, generation: Int)?
    private var sink: HostPictureSink?
    /// Where the Host has the window.
    private var placement: Placement?
    /// The size of the window that the pictures show, in the Host's logical pixels.
    private var pictured: HostWindowState.Size?
    private var sizeCheck: Task<Void, Never>?
    private var settle: Task<Void, Never>?
    /// The `take`, `resize` or `give` that is not answered yet.
    private var request: Task<Void, Never>?
    /// Set when the media channel dropped this stream: a new one needs a new connection.
    private var lostGeneration: Int?
    /// An earlier window of the same Host window, whose `give` has to arrive first.
    private var predecessor: HostWindowController?
    private let closed: (HostWindowController) -> Void

    var isBusy: Bool { request != nil }

    private var isSeen: Bool { window.occlusionState.contains(.visible) }

    /// `opened` is set for a window that the Host has already placed on its canvas.
    init(
        _ host: HostWindow, size: NSSize, opened: Placement?, predecessor: HostWindowController?, session: any HostSession,
        closed: @escaping (HostWindowController) -> Void
    ) {
        address = host.address
        self.session = session
        self.predecessor = predecessor
        self.closed = closed
        state = opened.map { HostWindowState(opened: $0) } ?? HostWindowState()
        view = HostVideoView(terminal: host.terminal)
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.title = host.title
        window.subtitle = "Host"
        window.contentMinSize = NSSize(width: 200, height: 120)
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentView = view
        window.initialFirstResponder = view
        window.makeFirstResponder(view)
        window.delegate = self
        view.pictureSize = CGSize(width: host.width, height: host.height)
        view.showThumbnail(
            session.pictures[host.address].flatMap { NSBitmapImageRep(data: $0.jpeg)?.cgImage })
        if let opened {
            view.pictureSize = CGSize(width: opened.width, height: opened.height)
            perform(.openStream(opened))
        }
    }

    func apply(_ event: HostWindowState.Event) {
        state.handle(event).forEach(perform)
    }

    /// The content's size, which the Host is asked for once it stays.
    func sizeChanged() {
        let size = view.bounds.size
        apply(.sized(.init(width: Int(size.width), height: Int(size.height), scale: Int(window.backingScaleFactor))))
    }

    /// The session has no notification of its own for its changes, so the coordinator calls this regularly.
    func checkConnection() {
        switch session.state {
        case .ready:
            guard lostGeneration.map({ $0 != session.media.generation }) ?? true else { return }
            lostGeneration = nil
            apply(.ready)
        case .connecting, .unavailable:
            lostGeneration = nil
            apply(.connectionLost)
        // Streaming, or the feature was switched off: the Host has its windows again.
        case .suspended: apply(.gone)
        case .locked: apply(.hostLocked)
        }
    }

    /// Returns when the Host has answered everything that was asked.
    func idle() async {
        while let running = request {
            await running.value
            if request == running { request = nil }
        }
    }

    private func perform(_ action: HostWindowState.Action) {
        switch action {
        case .settleLater:
            settle?.cancel()
            settle = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                if !Task.isCancelled { self?.apply(.settled) }
            }
        case .take(let size): ask(size, resize: false)
        case .resize(let size): ask(size, resize: true)
        case .openStream(let placement): openStream(placement)
        case .updateStream(let placement):
            self.placement = placement
            stream.map { $0.channel.send(.geometry(placement), on: $0.number) }
            checkSizeLater()
        case .closeStream: closeStream()
        case .give:
            let (session, address) = (session, address)
            request = Task {
                // Nothing to do on a failure: the Host tries a refused one again, and without a connection it gives
                // every window back by itself.
                try? await session.give(address)
            }
        case .waiting(let reason): view.showWaiting(reason)
        case .follow(let size): follow(size)
        case .showFailure(let message):
            view.releaseInput()
            view.showFailure(message)
        case .close:
            settle?.cancel()
            sizeCheck?.cancel()
            window.delegate = nil
            window.close()
            closed(self)
        }
    }

    private func ask(_ size: HostWindowState.Size, resize: Bool) {
        request = Task {
            await predecessor?.idle()
            predecessor = nil
            do throws(HostRequestError) {
                let placement =
                    resize
                    ? try await session.resize(address, width: size.width, height: size.height, scale: size.scale)
                    : try await session.take(address, width: size.width, height: size.height, scale: size.scale)
                apply(.answered(placement))
            } catch {
                apply(.refused(error))
            }
        }
    }

    private func openStream(_ placement: Placement) {
        self.placement = placement
        let channel = session.media
        let generation = channel.generation
        let sink = HostPictureSink(channel: channel, layer: view.video, seen: isSeen) { [weak self] sink, event in
            self?.receive(event, from: sink)
        }
        let number = sink.open(with: .capture(placement))
        self.sink = sink
        stream = (number, channel, generation)
        view.send = { channel.send($0, on: number) }
        if window.isKeyWindow { view.focused() }
        checkSizeLater()
    }

    private func closeStream() {
        guard let stream else { return }
        view.releaseInput()
        forgetStream()
        stream.channel.close(stream.number, reason: "closed")
    }

    private func forgetStream() {
        view.send = nil
        sink = nil
        stream = nil
        pictured = nil
        sizeCheck?.cancel()
    }

    /// Looks at the pictures' size once an answer of the Host and the pictures it made have had time to arrive.
    private func checkSizeLater() {
        sizeCheck?.cancel()
        sizeCheck = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, let pictured else { return }
            apply(.pictured(pictured))
        }
    }

    /// The application changed its window by itself: the Mac window takes that size, with its title bar where it was.
    private func follow(_ size: HostWindowState.Size) {
        guard let area = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let content = NSRect(
            x: 0, y: 0, width: max(CGFloat(size.width), window.contentMinSize.width),
            height: max(CGFloat(size.height), window.contentMinSize.height))
        var frame = window.frameRect(forContentRect: content)
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(frame.fitted(into: area), display: true)
    }

    private func receive(_ event: HostPictureSink.Event, from sink: HostPictureSink) {
        // Events of a stream that was closed here may still be on their way.
        guard sink === self.sink else { return }
        switch event {
        case .size(let width, let height):
            if let placement {
                // The window can have another size than the placement says: an application may change its own. A
                // magnified picture does not say which.
                let scale = placement.scale
                pictured =
                    min(width, height) > HostPictureDecoder.smallestSide
                    ? .init(width: width / scale, height: height / scale, scale: scale) : nil
                view.pictureSize = CGSize(
                    width: pictured?.width ?? placement.width, height: pictured?.height ?? placement.height)
                checkSizeLater()
            }
            view.hideThumbnail()
        case .title(let title): window.title = title
        case .closed(let reason):
            if reason == "disconnected" { lostGeneration = stream?.generation }
            view.releaseInput()
            forgetStream()
            apply(.streamClosed(reason: reason))
        }
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        apply(.closedByUser)
        return false
    }

    func windowDidResize(_ notification: Notification) { sizeChanged() }

    func windowDidChangeBackingProperties(_ notification: Notification) { sizeChanged() }

    func windowDidChangeOcclusionState(_ notification: Notification) { sink?.setSeen(isSeen) }

    func windowDidBecomeKey(_ notification: Notification) {
        if stream != nil { view.focused() }
    }

    func windowDidResignKey(_ notification: Notification) {
        view.releaseInput()
        stream.map { $0.channel.send(.focus(false), on: $0.number) }
    }
}
