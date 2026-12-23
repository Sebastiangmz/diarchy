import AppKit
import ApplicationServices

/// Another application's windows as Accessibility sees them.
final class AXWindows {
    private typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    /// Which window an element is; without it a key could land in another window of the same application.
    private static let windowID = PrivateSymbol.named(
        "_AXUIElementGetWindow",
        in: "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices",
        as: GetWindow.self)
    static var isSupported: Bool { windowID != nil }

    /// How long to wait for an answer. Input waits with it: on a busy Mac a click comes late rather than not at all.
    private static let limit = Duration.seconds(1)

    private let pid: pid_t
    private let application: AXUIElement
    /// An application that did not answer is not asked again for a second: each question to a hung one costs the whole
    /// time limit, and all sent windows share one input queue.
    private var silentUntil = ContinuousClock.now
    var answers: Bool { ContinuousClock.now >= silentUntil }

    init(pid: pid_t) {
        self.pid = pid
        application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, Float(Self.limit / .seconds(1)))
    }

    /// Asks the application something and waits as long as it takes. macOS looks up the permission for each application at
    /// the first question, and the first click from the Host must not wait for that, or be dropped because of it.
    static func meet(_ pid: pid_t) {
        DispatchQueue.global(qos: .userInitiated).async {
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, 5)
            var value: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(application, kAXFrontmostAttribute as CFString, &value)
        }
    }

    var isFrontmost: Bool { value(of: application, kAXFrontmostAttribute) as? Bool == true }
    var isHidden: Bool { value(of: application, kAXHiddenAttribute) as? Bool == true }

    /// The window the application would give a click at this point of the screen.
    func window(at point: CGPoint) -> CGWindowID? {
        var element: AXUIElement?
        let answered = ask { AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &element) }
        return answered ? element.flatMap(Self.id(of:)) : nil
    }

    /// Whether the application lists the window, and whether it is minimised; `listed` is `nil` without an answer.
    func presence(of window: CGWindowID) -> (listed: Bool?, minimized: Bool) {
        guard let elements = value(of: application, kAXWindowsAttribute) as? [AXUIElement] else { return (nil, false) }
        guard let element = elements.first(where: { Self.id(of: $0) == window }) else { return (false, false) }
        return (true, value(of: element, kAXMinimizedAttribute) as? Bool == true)
    }

    /// The window that gets the application's keys.
    var focusedWindow: CGWindowID? {
        // The attribute is documented to hold an element.
        value(of: application, kAXFocusedWindowAttribute).flatMap { Self.id(of: $0 as! AXUIElement) }
    }

    func activate(_ window: CGWindowID) {
        // Both, because macOS lets an application that is not active only ask for the activation of another one.
        NSRunningApplication(processIdentifier: pid)?.activate()
        set(application, kAXFrontmostAttribute)
        let elements = value(of: application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        guard let element = elements.first(where: { Self.id(of: $0) == window }) else { return }
        set(element, kAXMainAttribute)
        _ = ask { AXUIElementPerformAction(element, kAXRaiseAction as CFString) }
    }

    private func set(_ element: AXUIElement, _ attribute: String) {
        _ = ask { AXUIElementSetAttributeValue(element, attribute as CFString, kCFBooleanTrue) }
    }

    private func value(of element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return ask { AXUIElementCopyAttributeValue(element, attribute as CFString, &value) } ? value : nil
    }

    private func ask(_ question: () -> AXError) -> Bool {
        guard answers else { return false }
        let start = ContinuousClock.now
        let error = question()
        // The error alone does not tell: an application can also refuse at once.
        if error == .cannotComplete, ContinuousClock.now - start >= Self.limit * 0.8 {
            silentUntil = .now + .seconds(1)
        }
        return error == .success
    }

    private static func id(of element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return windowID?(element, &id) == .success ? id : nil
    }
}
