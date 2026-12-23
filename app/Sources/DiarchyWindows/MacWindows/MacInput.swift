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
    static var isSupported: Bool { setWindowLocation != nil && AXWindows.isSupported && WindowList.isSupported }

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
    /// Where the Host's pointer was last, and the window that was under it.
    private var place: (point: CGPoint, under: Aim)?
    /// While a button is down, the window it went down on and where the sent window was then: a drag of the title bar moves
    /// the window, and the Host's pointer must not move with it.
    private var grab: (frame: CGRect, under: Aim)?
    private var over = false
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
        // A message can still be on its way when the window stops being sent.
        guard !over else { return }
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
                guard activate() else { return }
            }
            events.forEach(post)
        default:
            break
        }
    }

    /// The window is not sent any more: lets go of everything and takes nothing else.
    func close() {
        releaseAll()
        over = true
    }

    /// Lets go of every key and button, when the Host's window lost the keyboard or the connection.
    func releaseAll() {
        for code in buttons {
            buttons.remove(code)
            postButton(code, pressed: false)
        }
        grab = nil
        if let end = scroll.end() { post(end) }
        post(keyboard.releaseAll())
        followRepeat()
    }

    private func move(x: Double, y: Double) {
        guard let sent = entry()?.frame else { return }
        let point = PointerMap.point(x: x, y: y, window: grab?.frame ?? sent)
        let previous = place?.point ?? point
        var under = grab?.under ?? aim(at: point, sent: sent)
        // The application counts from where its window is now.
        if under.window == window { under.origin = sent.origin }
        place = (point, under)
        let held = buttons.min()
        let type: CGEventType =
            switch held {
            case nil: .mouseMoved
            case Evdev.left: .leftMouseDragged
            case Evdev.right: .rightMouseDragged
            default: .otherMouseDragged
            }
        guard let event = mouseEvent(type, button: held ?? Evdev.left, at: point, under: under) else { return }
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
            guard activate(), let frame = grab?.frame ?? entry()?.frame else { return }
            // Activating can have brought something up.
            let under = grab?.under ?? aim(at: place.point, sent: frame)
            grab = (frame, under)
            self.place = (place.point, under)
            buttons.insert(code)
            _ = clicks.press(button: code, at: place.point, time: ProcessInfo.processInfo.systemUptime)
            postButton(code, pressed: true)
        } else {
            buttons.remove(code)
            postButton(code, pressed: false)
            if buttons.isEmpty { grab = nil }
        }
    }

    private func postButton(_ code: UInt16, pressed: Bool) {
        guard let place else { return }
        let type: CGEventType =
            switch code {
            case Evdev.left: pressed ? .leftMouseDown : .leftMouseUp
            case Evdev.right: pressed ? .rightMouseDown : .rightMouseUp
            default: pressed ? .otherMouseDown : .otherMouseUp
            }
        guard let event = mouseEvent(type, button: code, at: place.point, under: place.under) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks.count))
        event.setDoubleValueField(.mouseEventPressure, value: pressed ? 1 : 0)
        event.postToPid(pid)
    }

    /// The window an event at `point` is for: the sent one, or one attached to it that is in front there.
    private func aim(at point: CGPoint, sent: CGRect) -> Aim {
        guard let front = WindowList.attached(to: window).first(where: { $0.frame.contains(point) }) else {
            return Aim(window: window, origin: sent.origin)
        }
        // macOS can put a window of its own look in front of a sheet, and the application knows which one takes the
        // click. For a menu (above the normal level) it names the window the menu came from instead.
        if front.layer < Int(CGWindowLevelForKey(.popUpMenuWindow)), let hit = application.window(at: point), hit != window,
            let entry = WindowList.entry(of: hit)
        {
            return Aim(window: hit, origin: entry.frame.origin)
        }
        return Aim(window: front.id, origin: front.frame.origin)
    }

    private func mouseEvent(_ type: CGEventType, button: UInt16, at point: CGPoint, under: Aim) -> CGEvent? {
        // Left, right and middle are 0, 1 and 2 on both sides; so are the two side buttons, 3 and 4.
        let number = UInt32(button - Evdev.left)
        guard
            let event = CGEvent(
                mouseEventSource: shared.source, mouseType: type, mouseCursorPosition: point,
                mouseButton: CGMouseButton(rawValue: number) ?? .center)
        else { return nil }
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
        stamp(event, at: point, under: under)
        return event
    }

    private func post(_ scroll: MacScroll) {
        guard let frame = entry()?.frame,
            let event = CGEvent(
                scrollWheelEvent2Source: shared.source, units: scroll.lines ? .line : .pixel, wheelCount: 2,
                wheel1: scroll.y, wheel2: scroll.x, wheel3: 0)
        else { return }
        if scroll.phase != .wheel {
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: scroll.phase.rawValue)
        }
        let point = place?.point ?? CGPoint(x: frame.midX, y: frame.midY)
        event.location = point
        stamp(event, at: point, under: place?.under ?? Aim(window: window, origin: frame.origin))
        event.postToPid(pid)
    }

    private func stamp(_ event: CGEvent, at point: CGPoint, under: Aim) {
        event.flags = keyboard.flags
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        for field in Self.windowFields { event.setIntegerValueField(field, value: Int64(under.window)) }
        Self.setWindowLocation?(event, CGPoint(x: point.x - under.origin.x, y: point.y - under.origin.y))
    }

    private func post(_ keys: [MacKey]) {
        // Presses are dropped when the window cannot take them; releases always go.
        let ready = !keys.contains(where: \.pressed) || activate()
        for key in keys where ready || !key.pressed {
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

    /// A Mac application takes clicks only while it is active, and keys go to its key window. False when the window is
    /// not on the screen: what is typed then would reach another window of the application.
    private func activate() -> Bool {
        if shared.activated != window || !application.isFrontmost {
            application.activate(window)
            let deadline = ContinuousClock.now + .milliseconds(300)
            while !application.hasKeyboard(window), ContinuousClock.now < deadline { usleep(5_000) }
            shared.activated = window
        }
        return entry()?.onscreen == true
    }

    private func entry() -> WindowRecord? { WindowList.entry(of: window) }

    private struct Aim {
        var window: CGWindowID
        var origin: CGPoint
    }

    private enum Evdev {
        static let left: UInt16 = 272, right: UInt16 = 273, extra: UInt16 = 276
    }
}

/// The window server's list, read as `WindowRecord`s.
enum WindowList {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias CopyAssociated = @convention(c) (Int32, CGWindowID) -> Unmanaged<CFArray>?
    private static let skyLight = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    private static let connection = PrivateSymbol.named("SLSMainConnectionID", in: skyLight, as: MainConnection.self)
    private static let associated = PrivateSymbol.named(
        "SLSCopyAssociatedWindows", in: skyLight, as: CopyAssociated.self)
    static var isSupported: Bool { connection != nil && associated != nil }

    static func onScreen() -> [WindowRecord] { records(CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)) }

    /// The windows that hang from a window (menus, popovers, sheets, child windows), front to back. ScreenCaptureKit
    /// puts them in its picture, and widens the picture when they reach out of it.
    static func attached(to window: CGWindowID) -> [WindowRecord] {
        guard let connection, let associated,
            let ids = associated(connection(), window)?.takeRetainedValue() as? [CGWindowID]
        else { return [] }
        return ids.filter { $0 != window }.compactMap(entry(of:)).filter(\.onscreen)
    }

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
