import AVFoundation
import AppKit
import Carbon.HIToolbox
import DiarchyWindowsCore

/// The content of a Host window: the picture, the message over it, and the input that goes to the Host.
final class HostVideoView: NSView {
    let video = AVSampleBufferDisplayLayer()
    /// Where the input goes; set while the window has a stream.
    var send: ((MediaMessage) -> Void)?
    /// The Host window's size in its logical pixels, which is what the picture shows.
    var pictureSize = CGSize(width: 1, height: 1)

    private var keys: HostKeyTranslator
    private var scroll = HostScroll()
    private var lift: Task<Void, Never>?
    private let thumbnail = CALayer()
    private var notice: HostNotice?
    private var pointer = NSCursor.arrow
    private var pointerInPicture = false
    /// Buttons that went down on the picture: a drag and the release belong to the window wherever they end.
    private var pressed: Set<UInt16> = []

    init(terminal: Bool) {
        keys = HostKeyTranslator(terminal: terminal, iso: KBGetLayoutType(Int16(LMGetKbdType())) == kKeyboardISO)
        super.init(frame: .zero)
        layer = CALayer()
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        thumbnail.contentsGravity = .resizeAspect
        video.videoGravity = .resizeAspect
        layer?.addSublayer(thumbnail)
        layer?.addSublayer(video)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Window of the host")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumbnail.frame = bounds
        video.frame = bounds
        CATransaction.commit()
    }

    /// The last picture of the overview, until the first one of the stream arrives.
    func showThumbnail(_ image: CGImage?) { thumbnail.contents = image }

    func hideThumbnail() { thumbnail.contents = nil }

    // MARK: - Messages over the picture

    func showReconnecting(_ reconnecting: Bool) {
        setNotice(reconnecting ? HostNotice(message: "Reconnecting…", close: false) : nil)
    }

    func showFailure(_ message: String) {
        setNotice(HostNotice(message: message, close: true))
    }

    private func setNotice(_ next: HostNotice?) {
        notice?.removeFromSuperview()
        notice = next
        guard let next else { return }
        next.frame = bounds
        next.autoresizingMask = [.width, .height]
        addSubview(next)
        NSCursor.arrow.set()
        NSAccessibility.post(element: next, notification: .layoutChanged)
    }

    // MARK: - Keyboard

    /// The window became key.
    func focused() {
        send?(.focus(true))
        forward(keys.focused(Self.modifiers(NSEvent.modifierFlags)))
    }

    /// The window lost the keyboard, or its stream is about to end.
    func releaseInput() {
        pressed = []
        forward(keys.releaseAll())
        if pointerInPicture { send?(.pointerLeft) }
        pointerInPicture = false
    }

    private var listening: Bool { notice == nil && window?.isKeyWindow == true }

    override func keyDown(with event: NSEvent) {
        // Never up the responder chain: a key the Host gets must not beep on the Mac.
        guard listening else { return }
        forward(keys.keyDown(keyCode: event.keyCode, flags: Self.modifiers(event.modifierFlags)))
    }

    override func keyUp(with event: NSEvent) {
        guard listening else { return }
        forward(keys.keyUp(keyCode: event.keyCode, flags: Self.modifiers(event.modifierFlags)))
    }

    override func flagsChanged(with event: NSEvent) {
        guard listening else { return }
        forward(keys.modifiersChanged(Self.modifiers(event.modifierFlags), keyCode: event.keyCode))
    }

    /// Command and Control combinations, Tab and Escape come here before the menu and the key view loop.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, listening, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = Self.modifiers(event.modifierFlags)
        if HostKeyTranslator.staysWithMac(
            keyCode: event.keyCode, characters: event.charactersIgnoringModifiers ?? "", flags: flags,
            iso: KBGetLayoutType(Int16(LMGetKbdType())) == kKeyboardISO)
        {
            return false
        }
        forward(keys.keyDown(keyCode: event.keyCode, flags: flags))
        return true
    }

    private func forward(_ messages: [MediaMessage]) {
        guard let send else { return }
        messages.forEach(send)
    }

    private static func modifiers(_ flags: NSEvent.ModifierFlags) -> MacModifiers { MacModifiers(rawValue: flags.rawValue) }

    // MARK: - Pointer

    private var fit: PictureFit { PictureFit(window: pictureSize, view: bounds.size) }

    private func location(of event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    private func sendPointer(at point: CGPoint) {
        let target = fit.windowPoint(point)
        send?(.pointer(x: target.x, y: target.y))
    }

    /// The pointer moved with no button down.
    private func hover(_ event: NSEvent) {
        guard notice == nil, pressed.isEmpty else { return }
        let point = location(of: event)
        let inside = fit.rect.contains(point) && bounds.contains(point)
        if inside {
            sendPointer(at: point)
        } else if pointerInPicture {
            send?(.pointerLeft)
        }
        pointerInPicture = inside
        (inside ? pointer : .arrow).set()
    }

    override func mouseMoved(with event: NSEvent) { hover(event) }
    override func mouseEntered(with event: NSEvent) { hover(event) }
    override func mouseExited(with event: NSEvent) { hover(event) }
    override func cursorUpdate(with event: NSEvent) { (pointerInPicture && notice == nil ? pointer : .arrow).set() }

    private func press(_ event: NSEvent, _ button: UInt16) {
        let point = location(of: event)
        guard notice == nil, fit.rect.contains(point) else { return }
        window?.makeFirstResponder(self)
        pressed.insert(button)
        pointerInPicture = true
        sendPointer(at: point)
        forward(keys.button(button, pressed: true, flags: Self.modifiers(event.modifierFlags)))
    }

    private func drag(_ event: NSEvent) {
        guard !pressed.isEmpty else { return }
        sendPointer(at: location(of: event))
    }

    private func release(_ event: NSEvent, _ button: UInt16) {
        guard pressed.remove(button) != nil else { return }
        sendPointer(at: location(of: event))
        forward(keys.button(button, pressed: false, flags: Self.modifiers(event.modifierFlags)))
        hover(event)
    }

    /// evdev codes: left, right, middle, then the two side buttons (back and forward).
    private static func button(_ event: NSEvent) -> UInt16? {
        let codes: [UInt16] = [272, 273, 274, 275, 276]
        return codes.indices.contains(event.buttonNumber) ? codes[event.buttonNumber] : nil
    }

    override func mouseDown(with event: NSEvent) { press(event, 272) }
    override func mouseDragged(with event: NSEvent) { drag(event) }
    override func mouseUp(with event: NSEvent) { release(event, 272) }
    override func rightMouseDown(with event: NSEvent) { press(event, 273) }
    override func rightMouseDragged(with event: NSEvent) { drag(event) }
    override func rightMouseUp(with event: NSEvent) { release(event, 273) }
    override func otherMouseDown(with event: NSEvent) { Self.button(event).map { press(event, $0) } }
    override func otherMouseDragged(with event: NSEvent) { drag(event) }
    override func otherMouseUp(with event: NSEvent) { Self.button(event).map { release(event, $0) } }

    override func scrollWheel(with event: NSEvent) {
        let point = location(of: event)
        guard notice == nil, fit.rect.contains(point) else { return }
        var motions: [WheelMotion] = []
        if event.hasPreciseScrollingDeltas {
            motions = scroll.trackpad(
                dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, phase: Self.phase(event.phase),
                momentum: Self.phase(event.momentumPhase))
        } else if let motion = scroll.wheel(
            dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, shift: event.modifierFlags.contains(.shift))
        {
            motions = [motion]
        }
        if !motions.isEmpty {
            // A window that is not key has no keys down: it gets the scrolling alone.
            if listening { forward(keys.wheel(flags: Self.modifiers(event.modifierFlags))) }
            sendPointer(at: point)
            motions.forEach { send?(.wheel($0)) }
        }
        liftLater()
    }

    /// Momentum follows the end of a gesture at once; without it the fingers are reported as lifted.
    private func liftLater() {
        lift?.cancel()
        guard scroll.liftPending else { return }
        lift = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, let self, let motion = scroll.lift() else { return }
            send?(.wheel(motion))
        }
    }

    private static func phase(_ phase: NSEvent.Phase) -> ScrollPhase {
        if phase.contains(.began) { return .began }
        if phase.contains(.changed) { return .changed }
        if phase.contains(.ended) { return .ended }
        if phase.contains(.cancelled) { return .cancelled }
        return .idle
    }

    // MARK: - The Host's pointer

    func setPointer(_ cursor: RemoteCursor) {
        pointer = Self.cursor(cursor)
        if pointerInPicture, notice == nil, window?.isKeyWindow == true { pointer.set() }
    }

    private static func cursor(_ cursor: RemoteCursor) -> NSCursor {
        switch cursor {
        case .arrow: return .arrow
        case .hidden: return NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
        case .picture(let hotspotX, let hotspotY, let width, let height, let scale, let pixels):
            guard let provider = CGDataProvider(data: pixels as CFData),
                let image = CGImage(
                    width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(
                        rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { return .arrow }
            let points = NSSize(width: CGFloat(width) / CGFloat(scale), height: CGFloat(height) / CGFloat(scale))
            return NSCursor(
                image: NSImage(cgImage: image, size: points),
                hotSpot: NSPoint(x: CGFloat(hotspotX) / CGFloat(scale), y: CGFloat(hotspotY) / CGFloat(scale)))
        }
    }
}

/// A message over the dimmed picture, with a button when there is nothing to wait for.
private final class HostNotice: NSView {
    init(message: String, close: Bool) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(close ? 0.8 : 0.55).cgColor
        let label = NSTextField(wrappingLabelWithString: message)
        label.textColor = .white
        label.alignment = .center
        label.font = .preferredFont(forTextStyle: .title3)
        var views: [NSView] = [label]
        if close {
            // `performClose` asks the window's delegate, like the red button.
            let button = NSButton(title: "Close", target: nil, action: #selector(NSWindow.performClose(_:)))
            button.keyEquivalent = "\r"
            views.append(button)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
        ])
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }
}
