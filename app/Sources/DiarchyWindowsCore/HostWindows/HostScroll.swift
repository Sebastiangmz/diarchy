/// The phase of a trackpad gesture, or of the momentum that macOS adds after it.
public enum ScrollPhase: Sendable { case idle, began, changed, ended, cancelled }

/// Turns the scrolling of a Mac window into wheel messages: down and right are positive on the Host.
public struct HostScroll: Sendable {
    /// The logical pixels of one notch, as Linux counts a wheel.
    private static let notch = 15.0
    /// macOS counts a wheel in lines; Linux applications scroll about three of them for a notch.
    private static let linesPerNotch = 3.0
    private static let lifted = WheelMotion(dx: 0, dy: 0, source: .fingersLifted)

    /// The gesture ended and no momentum has started: after a short wait `lift` says that the fingers left.
    public private(set) var liftPending = false

    public init() {}

    public mutating func trackpad(dx: Double, dy: Double, phase: ScrollPhase, momentum: ScrollPhase) -> [WheelMotion] {
        var motions: [WheelMotion] = []
        if dx != 0 || dy != 0 { motions.append(WheelMotion(dx: -dx, dy: -dy, source: .finger)) }
        if phase == .began || momentum == .began || momentum == .changed { liftPending = false }
        if phase == .ended || phase == .cancelled { liftPending = true }
        // Saying "lifted" before the Mac's momentum would make the Host's application add its own on top of it.
        if momentum == .ended || momentum == .cancelled {
            liftPending = false
            motions.append(Self.lifted)
        }
        return motions
    }

    public mutating func lift() -> WheelMotion? {
        guard liftPending else { return nil }
        liftPending = false
        return Self.lifted
    }

    /// A wheel with notches. `dx` and `dy` are the lines that macOS counted.
    public mutating func wheel(dx: Double, dy: Double, shift: Bool) -> WheelMotion? {
        // macOS turns Shift and the wheel into horizontal scrolling. The Host gets Shift and does the same itself.
        let (x, y) = shift && dy == 0 ? (0, dx) : (dx, dy)
        let across = Self.notches(x), down = Self.notches(y)
        guard across != 0 || down != 0 else { return nil }
        return WheelMotion(
            dx: Double(across) * Self.notch, dy: Double(down) * Self.notch, stepsX: across * 120, stepsY: down * 120,
            source: .wheel)
    }

    private static func notches(_ lines: Double) -> Int {
        guard lines != 0 else { return 0 }
        let count = max(1, Int((abs(lines) / linesPerNotch).rounded()))
        return lines > 0 ? -count : count
    }
}
