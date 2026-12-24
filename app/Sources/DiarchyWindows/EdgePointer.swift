import AppKit
import DiarchyCore
import DiarchyWindowsCore

/// Moves the pointer to the Host as the hand would: against the edge of the Mac's screens where the Host is. Lan Mouse looks
/// at the position of a mouse movement and at its distance, so one movement at the edge that goes on outward is enough.
struct EdgePointer: HostPointer {
    /// What every event that Diarchy posts carries in `eventSourceUserData`, so that it does not count as the hand.
    nonisolated private static let mark: Int64 = 0x4469_6172_6368_79

    nonisolated static func posted(_ event: CGEvent) -> Bool { event.getIntegerValueField(.eventSourceUserData) == mark }

    func crossToHost(side: KVMSide) {
        let screens = Self.screens()
        guard let pointer = CGEvent(source: nil)?.location, let edge = Self.edge(side, of: screens, near: pointer)
        else { return }
        Self.post(.mouseMoved, at: edge.point, delta: edge.outward)
    }

    /// One movement back from the Host. The pointer of this Mac stands still while Lan Mouse holds it, so only the
    /// distance says which way the hand goes.
    func pushToMac(side: KVMSide) {
        guard let pointer = CGEvent(source: nil)?.location,
            let edge = Self.edge(side, of: Self.screens(), near: pointer)
        else { return }
        Self.post(.mouseMoved, at: pointer, delta: CGVector(dx: -2 * edge.outward.dx, dy: -2 * edge.outward.dy))
    }

    /// Ends the drag under the pointer, whether the pointer is on this Mac or on the Host.
    func release() {
        guard let pointer = CGEvent(source: nil)?.location else { return }
        Self.post(.leftMouseUp, at: pointer)
    }

    /// Presses at `point`, in the coordinates of `NSScreen`: a drag of this Mac starts only from a press.
    func press(at point: NSPoint) {
        guard let top = NSScreen.screens.first?.frame.maxY else { return }
        Self.post(.leftMouseDown, at: CGPoint(x: point.x, y: top - point.y))
    }

    private static func post(_ type: CGEventType, at point: CGPoint, delta: CGVector = .zero) {
        guard
            let event = CGEvent(
                mouseEventSource: CGEventSource(stateID: .combinedSessionState), mouseType: type,
                mouseCursorPosition: point, mouseButton: .left)
        else { return }
        event.setIntegerValueField(.eventSourceUserData, value: mark)
        event.setDoubleValueField(.mouseEventDeltaX, value: delta.dx)
        event.setDoubleValueField(.mouseEventDeltaY, value: delta.dy)
        if type != .mouseMoved { event.setIntegerValueField(.mouseEventClickState, value: 1) }
        event.post(tap: .cghidEventTap)
    }

    /// The point of the outermost screen of that side that is closest to `pointer`, and a small step outward.
    static func edge(_ side: KVMSide, of screens: [CGRect], near pointer: CGPoint) -> (point: CGPoint, outward: CGVector)? {
        switch side {
        case .left:
            guard let screen = screens.min(by: { $0.minX < $1.minX }) else { return nil }
            return (CGPoint(x: screen.minX, y: inside(pointer.y, screen.minY, screen.maxY)), CGVector(dx: -4, dy: 0))
        case .right:
            guard let screen = screens.max(by: { $0.maxX < $1.maxX }) else { return nil }
            return (CGPoint(x: screen.maxX - 1, y: inside(pointer.y, screen.minY, screen.maxY)), CGVector(dx: 4, dy: 0))
        case .top:
            guard let screen = screens.min(by: { $0.minY < $1.minY }) else { return nil }
            return (CGPoint(x: inside(pointer.x, screen.minX, screen.maxX), y: screen.minY), CGVector(dx: 0, dy: -4))
        case .bottom:
            guard let screen = screens.max(by: { $0.maxY < $1.maxY }) else { return nil }
            return (CGPoint(x: inside(pointer.x, screen.minX, screen.maxX), y: screen.maxY - 1), CGVector(dx: 0, dy: 4))
        }
    }

    /// Away from the corners, where macOS may have an action of its own.
    private static func inside(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
        min(max(value, low + 40), high - 40)
    }

    private static func screens() -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map(CGDisplayBounds)
    }
}
