import AppKit
import ApplicationServices

/// The private functions this part needs, looked up by name so that a macOS without one of them is told apart.
enum PrivateSymbol {
    static func named<Function>(_ name: String, in library: String, as type: Function.Type) -> Function? {
        guard let handle = dlopen(library, RTLD_LAZY), let symbol = dlsym(handle, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }
}

/// Another application's windows as Accessibility sees them.
struct AXWindows {
    private typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    /// Which window an element is; without it a key could land in another window of the same application.
    private static let windowID = PrivateSymbol.named(
        "_AXUIElementGetWindow",
        in: "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices",
        as: GetWindow.self)
    static var isSupported: Bool { windowID != nil }

    private let pid: pid_t
    private let application: AXUIElement

    init(pid: pid_t) {
        self.pid = pid
        application = AXUIElementCreateApplication(pid)
        // An application that hangs must not hang the keys of all the others.
        AXUIElementSetMessagingTimeout(application, 0.25)
    }

    var isFrontmost: Bool { value(of: application, kAXFrontmostAttribute) as? Bool == true }
    var isHidden: Bool { value(of: application, kAXHiddenAttribute) as? Bool == true }

    /// The window the application would give a click at this point of the screen.
    func window(at point: CGPoint) -> CGWindowID? {
        var element: AXUIElement?
        let error = AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &element)
        return error == .success ? element.flatMap(Self.id(of:)) : nil
    }

    /// Whether the application lists the window, and whether it is minimised; `listed` is `nil` without an answer.
    func presence(of window: CGWindowID) -> (listed: Bool?, minimized: Bool) {
        guard let elements = value(of: application, kAXWindowsAttribute) as? [AXUIElement] else { return (nil, false) }
        guard let element = elements.first(where: { Self.id(of: $0) == window }) else { return (false, false) }
        return (true, value(of: element, kAXMinimizedAttribute) as? Bool == true)
    }

    /// Active and with this window as the one that gets the keys.
    func hasKeyboard(_ window: CGWindowID) -> Bool {
        guard isFrontmost, let focused = value(of: application, kAXFocusedWindowAttribute) else { return false }
        // The attribute is documented to hold an element.
        return Self.id(of: focused as! AXUIElement) == window
    }

    func activate(_ window: CGWindowID) {
        // Both, because macOS lets an application that is not active only ask for the activation of another one.
        NSRunningApplication(processIdentifier: pid)?.activate()
        AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let elements = value(of: application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        guard let element = elements.first(where: { Self.id(of: $0) == window }) else { return }
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }

    private func value(of element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }

    private static func id(of element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return windowID?(element, &id) == .success ? id : nil
    }
}
