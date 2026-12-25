import CoreGraphics
import Foundation

/// The left button at two places, section 6.1: where hardware events enter, before Lan Mouse, and at the end of the
/// session's events, behind it. While the hand is on the Host, Lan Mouse lets nothing through, so a press that does not
/// arrive behind it was made there.
///
/// It listens on a thread of its own, so that a busy main thread does not make a press look as if it never arrived.
/// Everything below `init` happens on that thread.
final class HandListener: @unchecked Sendable {
    /// A press that arrives behind Lan Mouse does so within this of arriving before it.
    private static let passage: CFTimeInterval = 0.015
    /// The longest that the hand's drag movements are held back; Lan Mouse takes the pointer within a fraction of it.
    private static let longestHold: CFTimeInterval = 1

    private let onDown: @MainActor @Sendable (_ onHost: Bool) -> Void
    private let onUp: @MainActor @Sendable () -> Void
    private let onMovement: @MainActor @Sendable () -> Void

    private var buttons: CFMachPort?
    private var behind: CFMachPort?
    private var movements: CFMachPort?
    private var drags: CFMachPort?
    private var holdUntil: CFAbsoluteTime?
    private var loop: CFRunLoop?
    private var stopped = false
    private var watching = false
    private var arrivedBehind = -CFTimeInterval.infinity
    /// A press that has not been seen behind Lan Mouse yet, and whether the button is up again.
    private var waiting: (timer: CFRunLoopTimer, released: Bool)?

    /// `nil` when macOS does not let this program listen.
    init?(
        onDown: @escaping @MainActor @Sendable (Bool) -> Void, onUp: @escaping @MainActor @Sendable () -> Void,
        onMovement: @escaping @MainActor @Sendable () -> Void
    ) {
        self.onDown = onDown
        self.onUp = onUp
        self.onMovement = onMovement
        let me = Unmanaged.passUnretained(self).toOpaque()
        buttons = Self.tap(.cghidEventTap, .headInsertEventTap, [.leftMouseDown, .leftMouseUp], me) {
            _, type, event, listener in
            Unmanaged<HandListener>.fromOpaque(listener!).takeUnretainedValue().button(type, event)
            return Unmanaged.passUnretained(event)
        }
        behind = Self.tap(.cgAnnotatedSessionEventTap, .tailAppendEventTap, [.leftMouseDown], me) {
            _, type, event, listener in
            Unmanaged<HandListener>.fromOpaque(listener!).takeUnretainedValue().pressBehind(type, event)
            return Unmanaged.passUnretained(event)
        }
        movements = Self.tap(
            .cgAnnotatedSessionEventTap, .tailAppendEventTap,
            [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged], me
        ) { _, type, event, listener in
            Unmanaged<HandListener>.fromOpaque(listener!).takeUnretainedValue().movement(type)
            return Unmanaged.passUnretained(event)
        }
        // Behind Lan Mouse too, but able to hold an event back from the programs.
        drags = Self.tap(.cgAnnotatedSessionEventTap, .headInsertEventTap, [.leftMouseDragged], me, .defaultTap) {
            _, type, event, listener in
            let held = Unmanaged<HandListener>.fromOpaque(listener!).takeUnretainedValue().holds(type, event)
            return held ? nil : Unmanaged.passUnretained(event)
        }
        guard buttons != nil, behind != nil, let movements, let drags else {
            for tap in taps { CFMachPortInvalidate(tap) }
            return nil
        }
        CGEvent.tapEnable(tap: movements, enable: false)
        CGEvent.tapEnable(tap: drags, enable: false)
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            loop = CFRunLoopGetCurrent()
            for tap in taps {
                CFRunLoopAddSource(loop, CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            }
            ready.signal()
            while !stopped { CFRunLoopRunInMode(.defaultMode, 3600, false) }
        }
        thread.name = "diarchy.files.hand"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    private var taps: [CFMachPort] { [buttons, behind, movements, drags].compactMap { $0 } }

    /// Keeps the hand's drag movements from the programs of this Mac, after a posted release that leaves the button
    /// down: a program that begins a drag in `mouseDragged` would begin a second one, which nothing ever ends.
    func holdDrags() {
        perform { listener in
            listener.holdUntil = CFAbsoluteTimeGetCurrent() + Self.longestHold
            if let drags = listener.drags { CGEvent.tapEnable(tap: drags, enable: true) }
        }
    }

    func letDrags() {
        perform { $0.endHold() }
    }

    private func endHold() {
        holdUntil = nil
        if let drags { CGEvent.tapEnable(tap: drags, enable: false) }
    }

    /// Listens to movements while the pointer is expected back, and only then.
    func watchPointer(_ on: Bool) {
        perform { listener in
            listener.watching = on
            if let movements = listener.movements { CGEvent.tapEnable(tap: movements, enable: on) }
        }
    }

    func stop() {
        perform { listener in
            listener.stopped = true
            listener.forget()
            for tap in listener.taps { CFMachPortInvalidate(tap) }
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
    }

    private func perform(_ work: @escaping @Sendable (HandListener) -> Void) {
        guard let loop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [self] in work(self) }
        CFRunLoopWakeUp(loop)
    }

    private static func tap(
        _ location: CGEventTapLocation, _ place: CGEventTapPlacement, _ types: [CGEventType],
        _ listener: UnsafeMutableRawPointer, _ options: CGEventTapOptions = .listenOnly, _ callback: CGEventTapCallBack
    ) -> CFMachPort? {
        let mask = types.reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        return CGEvent.tapCreate(
            tap: location, place: place, options: options, eventsOfInterest: mask, callback: callback,
            userInfo: listener)
    }

    /// macOS switches a tap off that it found too slow.
    private func switchedOff(_ type: CGEventType, _ tap: CFMachPort?) -> Bool {
        guard type == .tapDisabledByTimeout || type == .tapDisabledByUserInput, let tap else { return false }
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func button(_ type: CGEventType, _ event: CGEvent) {
        guard !switchedOff(type, buttons), !EdgePointer.posted(event) else { return }
        // The hand itself has let go or pressed anew.
        endHold()
        if type == .leftMouseDown {
            decide(onHost: true)
            if CFAbsoluteTimeGetCurrent() - arrivedBehind < Self.passage {
                tell { [onDown] in onDown(false) }
                return
            }
            let timer = CFRunLoopTimerCreateWithHandler(
                nil, CFAbsoluteTimeGetCurrent() + Self.passage, 0, 0, 0
            ) { [weak self] _ in self?.decide(onHost: true) }!
            CFRunLoopAddTimer(loop, timer, .commonModes)
            waiting = (timer, false)
        } else if waiting != nil {
            // Told after the press.
            waiting?.released = true
        } else {
            tell { [onUp] in onUp() }
        }
    }

    private func pressBehind(_ type: CGEventType, _ event: CGEvent) {
        guard !switchedOff(type, behind), !EdgePointer.posted(event) else { return }
        if waiting == nil {
            // The two can be served in either order.
            arrivedBehind = CFAbsoluteTimeGetCurrent()
        } else {
            decide(onHost: false)
        }
    }

    private func holds(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard !switchedOff(type, holdUntil == nil ? nil : drags), let holdUntil else { return false }
        guard CFAbsoluteTimeGetCurrent() < holdUntil else {
            endHold()
            return false
        }
        return !EdgePointer.posted(event)
    }

    /// Posted movements count too: Lan Mouse lets nothing through while it holds the pointer.
    private func movement(_ type: CGEventType) {
        guard !switchedOff(type, watching ? movements : nil), watching else { return }
        watching = false
        if let movements { CGEvent.tapEnable(tap: movements, enable: false) }
        tell { [onMovement] in onMovement() }
    }

    private func decide(onHost: Bool) {
        guard let released = waiting?.released else { return }
        forget()
        tell { [onDown] in onDown(onHost) }
        if released { tell { [onUp] in onUp() } }
    }

    private func forget() {
        if let waiting { CFRunLoopTimerInvalidate(waiting.timer) }
        waiting = nil
    }

    /// In order, on the main thread.
    private func tell(_ word: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { word() } }
    }
}
