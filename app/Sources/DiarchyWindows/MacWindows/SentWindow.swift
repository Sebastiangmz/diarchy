import AppKit
import CoreMedia
import DiarchyWindowsCore
@preconcurrency import ScreenCaptureKit

/// One Mac window on its way to the Host: the capture, the encoder, the stream of the media channel and the watch over the
/// window. It outlives a connection: a new one gets a new stream. State confined to `queue`.
final class SentWindow: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private struct Picture {
        var buffer: CVPixelBuffer
        /// Microseconds since the epoch.
        var capturedAt: UInt64
    }

    let id: CGWindowID
    private let pid: pid_t
    private let queue = DispatchQueue(label: "dev.sebastiangmz.diarchy.windows.send", qos: .userInteractive)
    private let media: any MediaChannel
    private let inputQueue: InputQueue
    private let input: InputTarget
    private let application: AXWindows
    /// The window and what macOS ties to it, wherever it is.
    private let filter: SCContentFilter
    /// The Host began to show the window, or lost it with the connection.
    private let hostShows: @Sendable (Bool) -> Void
    private let ended: @Sendable (SentWindow) -> Void
    /// What `S` says, with the latest title and size of the window.
    private var request: ShowRequest
    private var capture: SCStream?
    /// The picture's pixels, the part of the capture they show and the time between two, as it was last told.
    private var configured = (picture: CGSize.zero, shown: CGRect.zero, interval: CMTime.zero)
    /// The last changed picture or input from the Host.
    private var lastUse = ContinuousClock.now
    /// Where the window is in what ScreenCaptureKit captures: not at the corner when something hangs out to the left or
    /// above, or while a menu is open.
    private var offset = CGPoint.zero
    private var menuIsOpen = false
    /// While a menu is open its application is captured instead, on the display with this frame.
    private var display: CGRect?
    /// Pixels the Host can show; zero until it says.
    private var viewSize = CGSize.zero
    private var stream: UInt32?
    private var isShown = false
    /// Which stream a message or an encoded picture belongs to.
    private var opening = 0
    private var generation = 0
    private var flow = PictureFlow<Picture>()
    private var encoder: HEVCEncoder?
    private var encoderFailures = 0
    private var judge = SentWindowJudge()
    private var watch: DispatchSourceTimer?
    private var over = false
    private var shown: Result<Void, HostRequestError>?
    private var waiting: CheckedContinuation<Result<Void, HostRequestError>, Never>?

    init(
        window: MacWindow, filter: SCContentFilter, scale: Int, media: any MediaChannel, inputQueue: InputQueue,
        input: InputTarget, hostShows: @escaping @Sendable (Bool) -> Void, ended: @escaping @Sendable (SentWindow) -> Void
    ) {
        id = window.id
        pid = window.pid
        self.filter = filter
        self.media = media
        self.inputQueue = inputQueue
        self.input = input
        application = AXWindows(pid: window.pid)
        self.hostShows = hostShows
        self.ended = ended
        request = ShowRequest(
            title: window.title.isEmpty ? window.app : window.title, app: window.app, appID: window.bundleID,
            width: Int(window.frame.width), height: Int(window.frame.height), scale: scale, terminal: window.terminal)
    }

    /// Returns once the Host has the first picture.
    func start() async throws(HostRequestError) {
        let configuration = queue.sync { () -> SCStreamConfiguration in
            configured = wanted()
            return streamConfiguration()
        }
        let capture = SCStream(filter: filter, configuration: configuration, delegate: self)
        do {
            try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            queue.sync {
                self.capture = capture
                openStream()
                startWatching()
            }
            try await capture.startCapture()
        } catch {
            stop()
            throw HostRequestError(code: "internal", message: "macOS could not capture the window. Try again.")
        }
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.settle(.failure(HostRequestError(code: "timeout", message: "The host did not show the window. Try again.")))
        }
        let result = await withCheckedContinuation { continuation in
            queue.async {
                if let shown = self.shown { continuation.resume(returning: shown) } else { self.waiting = continuation }
            }
        }
        if case .failure(let error) = result {
            stop()
            throw error
        }
    }

    /// Gives the window back: the stream is closed and every key let go before this returns.
    func stop() {
        queue.sync { end(reason: "stopped") }
        inputQueue.queue.sync {}
    }

    func spaceChanged() {
        queue.async { self.judge.spaceChanged(now: ProcessInfo.processInfo.systemUptime) }
    }

    // MARK: - The stream of the media channel

    private func openStream() {
        opening += 1
        let opening = opening
        generation = media.generation
        let inputQueue = inputQueue.queue, input = input
        let stream = media.open { [weak self] message in
            switch message {
            case .focus, .key, .locks, .pointer, .pointerLeft, .button, .wheel:
                // Straight to the one input queue, which keeps the order across windows.
                inputQueue.async { input.handle(message) }
                guard let self else { return }
                queue.async { self.used() }
            default:
                if case .close = message { inputQueue.async { input.releaseAll() } }
                guard let self else { return }
                queue.async { self.receive(message, opening: opening) }
            }
        }
        self.stream = stream
        media.send(.show(request), on: stream)
        deliver(flow.restart())
    }

    private func receive(_ message: MediaMessage, opening: Int) {
        guard !over, opening == self.opening else { return }
        switch message {
        case .acknowledge(let sequence):
            settle(.success(()))
            tell(shown: true)
            deliver(flow.acknowledge(sequence))
        case .keyFrameRequest:
            deliver(flow.wantKeyFrame())
        case .viewSize(let width, let height):
            viewSize = CGSize(width: width, height: height)
            reconfigure()
        case .close(let reason):
            stream = nil
            tell(shown: false)
            let lost = reason == "disconnected"
            let text = lost ? "The connection to the host was lost." : "The host could not show the window: \(reason)"
            settle(.failure(HostRequestError(code: lost ? "disconnected" : "internal", message: text)))
            // After a lost connection the window goes over again; a window closed on the Host stays on the Mac.
            if !lost { end(reason: reason) }
        default:
            break
        }
    }

    private func tell(shown: Bool) {
        guard shown != isShown else { return }
        isShown = shown
        hostShows(shown)
    }

    // MARK: - Pictures

    private func wanted() -> (picture: CGSize, shown: CGRect, interval: CMTime) {
        let window = CGSize(width: request.width, height: request.height)
        let picture = PointerMap.pictureSize(window: window, scale: request.scale, view: viewSize)
        // ScreenCaptureKit delivers a still window as often as a busy one, and each picture is compared.
        let still = ContinuousClock.now - lastUse > .seconds(2)
        return (picture, CGRect(origin: offset, size: window), CMTime(value: 1, timescale: still ? 10 : 60))
    }

    private func streamConfiguration() -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = Int(configured.picture.width)
        configuration.height = Int(configured.picture.height)
        // The window and no more: a menu that reaches out of it would otherwise widen the picture and shrink the window.
        configuration.sourceRect = configured.shown
        configuration.minimumFrameInterval = configured.interval
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.scalesToFit = true
        configuration.queueDepth = 5
        return configuration
    }

    private func follow(_ frame: CGRect) -> Bool {
        let all = display ?? WindowList.attached(to: id).reduce(frame) { $0.union($1.frame) }
        let moved = CGPoint(x: frame.minX - all.minX, y: frame.minY - all.minY)
        guard moved != offset else { return false }
        offset = moved
        reconfigure()
        return true
    }

    private func followMenus(_ frame: CGRect) {
        let isOpen = !WindowList.menus(of: pid, on: frame).isEmpty
        guard isOpen != menuIsOpen else { return }
        menuIsOpen = isOpen
        guard isOpen else { return show(filter, on: nil, frame: frame) }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, _ in
            guard let self, let content else { return }
            // Read here and used on the queue only.
            nonisolated(unsafe) let read = content
            queue.async { self.showMenus(read) }
        }
    }

    private func showMenus(_ content: SCShareableContent) {
        guard menuIsOpen, let window = content.windows.first(where: { $0.windowID == id }),
            let application = window.owningApplication,
            let screen = content.displays.first(where: { $0.frame.contains(CGPoint(x: window.frame.midX, y: window.frame.midY)) })
        else { return }
        // The whole application, so that submenus come by themselves, without its other windows.
        let shown = Set(WindowList.attached(to: id).map(\.id) + [id])
        let others = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.windowLayer < MacWindowRules.menuLayer && !shown.contains($0.windowID)
        }
        show(
            SCContentFilter(display: screen, including: [application], exceptingWindows: others), on: screen.frame,
            frame: window.frame)
    }

    private func show(_ filter: SCContentFilter, on display: CGRect?, frame: CGRect) {
        guard let capture else { return }
        self.display = display
        capture.updateContentFilter(filter) { _ in }
        _ = follow(frame)
    }

    private func used() {
        lastUse = .now
        reconfigure()
    }

    private func reconfigure() {
        let size = wanted()
        guard size != configured, let capture else { return }
        configured = size
        capture.updateConfiguration(streamConfiguration()) { _ in }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        // A still window brings notices without a picture.
        guard type == .screen, !over, let buffer = sample.imageBuffer else { return }
        if let last = flow.newest?.buffer, PicturePixels.same(last, buffer) { return }
        // Something that hangs out moved the window inside the capture: this picture shows the wrong part.
        if let window = WindowList.entry(of: id), follow(window.frame) { return }
        used()
        let age = CMClockGetTime(CMClockGetHostTimeClock()) - sample.presentationTimeStamp
        let capturedAt = UInt64((Date().timeIntervalSince1970 - age.seconds) * 1_000_000)
        deliver(flow.offer(Picture(buffer: buffer, capturedAt: capturedAt)))
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        queue.async { self.end(reason: "closed") }
    }

    private func deliver(_ send: PictureFlow<Picture>.Send?) {
        guard let send, let stream else { return }
        let width = CVPixelBufferGetWidth(send.picture.buffer), height = CVPixelBufferGetHeight(send.picture.buffer)
        if encoder?.width != width || encoder?.height != height { encoder = HEVCEncoder(width: width, height: height) }
        guard let encoder else { return end(reason: "The Mac has no HEVC encoder for this window") }
        let opening = opening, sequence = send.sequence, capturedAt = send.picture.capturedAt
        encoder.encode(send.picture.buffer, keyFrame: send.keyFrame) { [weak self] output in
            guard let self else { return }
            queue.async {
                // The stream can be another one by now.
                guard !self.over, opening == self.opening else { return }
                guard let output else { return self.lost(sequence) }
                let picture = VideoPicture(
                    sequence: sequence, capturedAt: capturedAt, width: width, height: height,
                    isKeyFrame: output.keyFrame, data: output.data)
                self.transmit(picture, on: stream)
            }
        }
    }

    private func transmit(_ picture: VideoPicture, on stream: UInt32) {
        encoderFailures = 0
        media.send(.video(picture), on: stream)
    }

    private func lost(_ sequence: UInt32) {
        encoderFailures += 1
        guard encoderFailures < 4 else { return end(reason: "The Mac could not encode the window") }
        deliver(flow.lost(sequence))
    }

    // MARK: - The window

    private func startWatching() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.look() }
        timer.resume()
        watch = timer
    }

    private func look() {
        guard !over else { return }
        if stream == nil, media.generation != generation { openStream() }
        guard let window = WindowList.entry(of: id) else { return end(reason: "closed") }
        // A hidden application is still open, whatever it lists.
        let presence =
            window.onscreen ? (listed: true, minimized: false)
            : application.isHidden ? (listed: nil, minimized: false) : application.presence(of: id)
        let locked = CGSessionCopyCurrentDictionary() as? [String: Any]
        let verdict = judge.verdict(
            WindowPresence(
                onscreen: window.onscreen, listedByApplication: presence.listed, minimized: presence.minimized,
                screenLocked: locked?["CGSSessionScreenIsLocked"] as? Bool == true),
            now: ProcessInfo.processInfo.systemUptime)
        if let verdict { return end(reason: verdict.rawValue) }
        if !window.title.isEmpty, window.title != request.title {
            request.title = window.title
            if let stream { media.send(.title(window.title), on: stream) }
        }
        let width = Int(window.frame.width), height = Int(window.frame.height)
        if width != request.width || height != request.height {
            (request.width, request.height) = (width, height)
            // The Host counts its pointer in points of the window, whatever size its pictures are.
            if let stream {
                let size = Placement(
                    address: "", toplevel: "", output: "", x: 0, y: 0, width: width, height: height, scale: request.scale)
                media.send(.geometry(size), on: stream)
            }
        }
        followMenus(window.frame)
        // The size can have changed, or the window can have been still long enough.
        reconfigure()
    }

    private func settle(_ result: Result<Void, HostRequestError>) {
        guard shown == nil else { return }
        shown = result
        waiting?.resume(returning: result)
        waiting = nil
    }

    private func end(reason: String) {
        guard !over else { return }
        over = true
        watch?.cancel()
        watch = nil
        if let stream { media.close(stream, reason: reason) }
        stream = nil
        inputQueue.queue.async { [input] in input.close() }
        capture?.stopCapture { _ in }
        capture = nil
        encoder = nil
        settle(.failure(HostRequestError(code: "not_found", message: "The window was closed.")))
        ended(self)
    }
}
