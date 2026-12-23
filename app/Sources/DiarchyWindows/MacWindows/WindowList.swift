import CoreGraphics
import DiarchyWindowsCore
import Foundation

/// The private functions this part needs, looked up by name so that a macOS without one of them is told apart.
enum PrivateSymbol {
    static func named<Function>(_ name: String, in library: String, as type: Function.Type) -> Function? {
        guard let handle = dlopen(library, RTLD_LAZY), let symbol = dlsym(handle, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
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

    static func menus(of pid: pid_t, on frame: CGRect) -> [WindowRecord] {
        MacWindowRules.menus(onScreen(), of: pid, on: frame)
    }

    /// The windows that hang from a window (popovers, sheets, child windows, menus of panels), front to back. ScreenCaptureKit
    /// puts them in its picture, and widens the picture when they reach out of it.
    static func attached(to window: CGWindowID) -> [WindowRecord] {
        guard let connection, let associated,
            let ids = associated(connection(), window)?.takeRetainedValue() as? [CGWindowID]
        else { return [] }
        return ids.filter { $0 != window }.compactMap(entry(of:)).filter(\.onscreen)
    }

    /// Every window over this one, front to back.
    static func inFront(of window: CGWindowID) -> [WindowRecord] {
        records(CGWindowListCopyWindowInfo(.optionOnScreenAboveWindow, window))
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
