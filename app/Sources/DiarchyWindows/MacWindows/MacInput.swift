import AppKit
import DiarchyWindowsCore

/// Everything the Host types and clicks reaches the Mac through this one queue, so a key that follows a click in another
/// window arrives after it.
final class InputQueue: @unchecked Sendable {
    let queue = DispatchQueue(label: "dev.sebastiangmz.diarchy.windows.input", qos: .userInteractive)
    // Confined to `queue`, like the targets that use it.
    fileprivate let source = CGEventSource(stateID: .privateState)
    /// The window whose application was activated for the last input.
    fileprivate var activated: CGWindowID?
}

/// The input of one sent window, posted to its process only: the pointer does not move and no event tap (KVM) sees it.
/// State confined to `InputQueue.queue`.
final class InputTarget: @unchecked Sendable {
    private typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
    /// Without it a posted click lands somewhere else in the window.
    private static let setWindowLocation = PrivateSymbol.named(
        "CGEventSetWindowLocation", in: "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        as: SetWindowLocation.self)
    static var isSupported: Bool { setWindowLocation != nil && AXWindows.isSupported }

    /// The fields that name the window of a mouse event; 51 has no public name.
    private static let windowFields: [CGEventField] = [
        CGEventField(rawValue: 51)!, .mouseEventWindowUnderMousePointer,
        .mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
    ]
    private static let modifierBits: CGEventFlags = [
        .maskAlphaShift, .maskShift, .maskControl, .maskAlternate, .maskCommand, CGEventFlags(rawValue: 0x207F),
    ]

    private let shared: InputQueue
    private let window: CGWindowID
    private let pid: pid_t
    private let application: AXWindows
    private let repeatDelay: TimeInterval
    private let repeatInterval: TimeInterval
    private var keyboard: MacKeyTranslator
    private var clicks: ClickCounter
    private var scroll = ScrollTranslator()
    /// Buttons that are down, by evdev code.
    private var buttons: Set<UInt16> = []
    private var place: CGPoint?
    private var repeating: (key: UInt16, timer: DispatchSourceTimer)?

    init(
        shared: InputQueue, window: CGWindowID, pid: pid_t, terminal: Bool, iso: Bool,
        repeatDelay: TimeInterval, repeatInterval: TimeInterval, doubleClickInterval: TimeInterval
    ) {
        self.shared = shared
        self.window = window
        self.pid = pid
        application = AXWindows(pid: pid)
        self.repeatDelay = repeatDelay
        self.repeatInterval = repeatInterval
        keyboard = MacKeyTranslator(terminal: terminal, iso: iso)
        clicks = ClickCounter(interval: doubleClickInterval)
    }

    func handle(_ message: MediaMessage) {
        switch message {
        case .focus(let focused):
            // The Host's window has the keyboard again: activate anew, the Mac's user may have moved meanwhile.
            shared.activated = nil
            if !focused { releaseAll() }
        case .key(let code, let pressed):
            post(keyboard.key(code: code, pressed: pressed))
            followRepeat()
        case .locks(let caps, let num):
            keyboard.locks(caps: caps, num: num)
        case .pointer(let x, let y):
            move(x: x, y: y)
        case .button(let code, let pressed):
            button(code, pressed: pressed)
        case .wheel(let motion):
            let events = scroll.events(for: motion)
            guard !events.isEmpty else { return }
            if motion.source != .fingersLifted {
                post(keyboard.settle())
                activate()
            }
            events.forEach(post)
        default:
            break
        }
    }

    /// Lets go of every key and button, when the Host's window lost the keyboard or the stream is over.
    func releaseAll() {
        for code in buttons {
            buttons.remove(code)
            postButton(code, pressed: false, frame: frame())
        }
        if let end = scroll.end() { post(end) }
        post(keyboard.releaseAll())
        followRepeat()
    }

    private func move(x: Double, y: Double) {
        guard let frame = frame() else { return }
        let point = PointerMap.point(x: x, y: y, window: frame)
        let previous = place ?? point
        place = point
        let held = buttons.min()
        let type: CGEventType =
            switch held {
            case nil: .mouseMoved
            case Evdev.left: .leftMouseDragged
            case Evdev.right: .rightMouseDragged
            default: .otherMouseDragged
            }
        guard let event = mouseEvent(type, button: held ?? Evdev.left, at: point, in: frame) else { return }
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(point.x - previous.x))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(point.y - previous.y))
        if held != nil {
            event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks.count))
            event.setDoubleValueField(.mouseEventPressure, value: 1)
        }
        event.postToPid(pid)
    }

    private func button(_ code: UInt16, pressed: Bool) {
        guard (Evdev.left...Evdev.extra).contains(code), buttons.contains(code) != pressed, let place else { return }
        if pressed {
            post(keyboard.settle())
            activate()
            buttons.insert(code)
            _ = clicks.press(button: code, at: place, time: ProcessInfo.processInfo.systemUptime)
        } else {
            buttons.remove(code)
        }
        postButton(code, pressed: pressed, frame: frame())
    }

    private func postButton(_ code: UInt16, pressed: Bool, frame: CGRect?) {
        guard let place, let frame else { return }
        let type: CGEventType =
            switch code {
            case Evdev.left: pressed ? .leftMouseDown : .leftMouseUp
            case Evdev.right: pressed ? .rightMouseDown : .rightMouseUp
            default: pressed ? .otherMouseDown : .otherMouseUp
            }
        guard let event = mouseEvent(type, button: code, at: place, in: frame) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks.count))
        event.setDoubleValueField(.mouseEventPressure, value: pressed ? 1 : 0)
        event.postToPid(pid)
    }

    private func mouseEvent(_ type: CGEventType, button: UInt16, at point: CGPoint, in frame: CGRect) -> CGEvent? {
        // Left, right and middle are 0, 1 and 2 on both sides; so are the two side buttons, 3 and 4.
        let number = UInt32(button - Evdev.left)
        guard
            let event = CGEvent(
                mouseEventSource: shared.source, mouseType: type, mouseCursorPosition: point,
                mouseButton: CGMouseButton(rawValue: number) ?? .center)
        else { return nil }
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
        aim(event, at: point, in: frame)
        return event
    }

    private func post(_ scroll: MacScroll) {
        guard let frame = frame(),
            let event = CGEvent(
                scrollWheelEvent2Source: shared.source, units: scroll.lines ? .line : .pixel, wheelCount: 2,
                wheel1: scroll.y, wheel2: scroll.x, wheel3: 0)
        else { return }
        if scroll.phase != .wheel {
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: scroll.phase.rawValue)
        }
        let point = place ?? CGPoint(x: frame.midX, y: frame.midY)
        event.location = point
        aim(event, at: point, in: frame)
        event.postToPid(pid)
    }

    private func aim(_ event: CGEvent, at point: CGPoint, in frame: CGRect) {
        event.flags = keyboard.flags
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        for field in Self.windowFields { event.setIntegerValueField(field, value: Int64(window)) }
        Self.setWindowLocation?(event, CGPoint(x: point.x - frame.minX, y: point.y - frame.minY))
    }

    private func post(_ keys: [MacKey]) {
        if keys.contains(where: \.pressed) { activate() }
        for key in keys {
            guard let event = CGEvent(keyboardEventSource: shared.source, virtualKey: key.keyCode, keyDown: key.pressed)
            else { continue }
            // The arrows and the keypad carry flags of their own, which stay.
            event.flags = event.flags.subtracting(Self.modifierBits).union(key.flags)
            event.postToPid(pid)
        }
    }

    /// Posted keys do not repeat by themselves.
    private func followRepeat() {
        guard repeating?.key != keyboard.repeatingKey else { return }
        repeating?.timer.cancel()
        repeating = nil
        guard let key = keyboard.repeatingKey else { return }
        let timer = DispatchSource.makeTimerSource(queue: shared.queue)
        timer.schedule(deadline: .now() + repeatDelay, repeating: repeatInterval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            post(keyboard.repeatKey())
        }
        timer.resume()
        repeating = (key, timer)
    }

    /// A Mac application takes clicks only while it is active, and keys go to its key window.
    private func activate() {
        guard shared.activated != window || !application.isFrontmost else { return }
        application.activate(window)
        let deadline = ContinuousClock.now + .milliseconds(300)
        while !application.hasKeyboard(window), ContinuousClock.now < deadline { usleep(5_000) }
        shared.activated = window
    }

    private func frame() -> CGRect? { WindowList.entry(of: window)?.frame }

    private enum Evdev {
        static let left: UInt16 = 272, right: UInt16 = 273, extra: UInt16 = 276
    }
}

/// The window server's list, read as `WindowRecord`s.
enum WindowList {
    static func onScreen() -> [WindowRecord] { records(CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)) }

    /// Also a window that is off the screen; `nil` once it is destroyed.
    static func entry(of window: CGWindowID) -> WindowRecord? {
        // The array holds the identifiers themselves, not objects.
        var ids = [UnsafeRawPointer(bitPattern: UInt(window))]
        let array = CFArrayCreate(nil, &ids, ids.count, nil)
        return records(CGWindowListCreateDescriptionFromArray(array)).first
    }

    private static func records(_ entries: CFArray?) -> [WindowRecord] {
        (entries as? [[String: Any]] ?? []).compactMap(WindowRecord.init)
    }
}
