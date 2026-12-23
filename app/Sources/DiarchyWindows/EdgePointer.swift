import AppKit
import DiarchyCore
import DiarchyWindowsCore

/// Moves the pointer to the Host as the hand would: against the edge of the Mac's screens where the Host is. Lan Mouse looks
/// at the position of a mouse movement and at its distance, so one movement at the edge that goes on outward is enough.
struct EdgePointer: HostPointer {
    func crossToHost(side: KVMSide) {
        let screens = Self.screens()
        guard let pointer = CGEvent(source: nil)?.location, let edge = Self.edge(side, of: screens, near: pointer),
            let move = CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: edge.point, mouseButton: .left)
        else { return }
        move.setDoubleValueField(.mouseEventDeltaX, value: edge.outward.dx)
        move.setDoubleValueField(.mouseEventDeltaY, value: edge.outward.dy)
        move.post(tap: .cghidEventTap)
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
