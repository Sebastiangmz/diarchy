import CoreGraphics
import Foundation

/// How often a button was pressed in the same place, for double and triple clicks: posted events carry the number.
public struct ClickCounter: Sendable {
    private let interval: TimeInterval
    private var last: (button: UInt16, place: CGPoint, time: TimeInterval)?
    public private(set) var count = 1

    public init(interval: TimeInterval) {
        self.interval = interval
    }

    public mutating func press(button: UInt16, at place: CGPoint, time: TimeInterval) -> Int {
        if let last, last.button == button, time - last.time <= interval,
            abs(last.place.x - place.x) <= 4, abs(last.place.y - place.y) <= 4
        {
            count += 1
        } else {
            count = 1
        }
        last = (button, place, time)
        return count
    }
}

/// One scroll event to post: notches as lines, fingers as pixels in a gesture with a beginning and an end.
public struct MacScroll: Equatable, Sendable {
    /// The values of `kCGScrollWheelEventScrollPhase`; `wheel` is no gesture.
    public enum Phase: Int64, Sendable { case wheel = 0, began = 1, changed = 2, ended = 4 }

    public var lines: Bool
    /// macOS counts up and left as positive.
    public var x: Int32
    public var y: Int32
    public var phase: Phase

    public init(lines: Bool, x: Int32, y: Int32, phase: Phase) {
        self.lines = lines
        self.x = x
        self.y = y
        self.phase = phase
    }
}

public struct ScrollTranslator: Sendable {
    /// 120ths of a notch, or pixels, that did not make a whole step yet.
    private var restX = 0.0
    private var restY = 0.0
    private var gesture = false

    public init() {}

    public mutating func events(for motion: WheelMotion) -> [MacScroll] {
        switch motion.source {
        case .fingersLifted:
            return end().map { [$0] } ?? []
        case .finger:
            let phase: MacScroll.Phase = gesture ? .changed : .began
            if !gesture { (restX, restY, gesture) = (0, 0, true) }
            let (x, y) = whole(motion.dx, motion.dy, per: 1)
            return [MacScroll(lines: false, x: x, y: y, phase: phase)]
        case .wheel:
            guard motion.stepsX != 0 || motion.stepsY != 0 else {
                let (x, y) = whole(motion.dx, motion.dy, per: 1)
                return x == 0 && y == 0 ? [] : [MacScroll(lines: false, x: x, y: y, phase: .wheel)]
            }
            let (x, y) = whole(Double(motion.stepsX), Double(motion.stepsY), per: 120)
            return x == 0 && y == 0 ? [] : [MacScroll(lines: true, x: x, y: y, phase: .wheel)]
        }
    }

    /// The end of a gesture that is still open.
    public mutating func end() -> MacScroll? {
        guard gesture else { return nil }
        (restX, restY, gesture) = (0, 0, false)
        return MacScroll(lines: false, x: 0, y: 0, phase: .ended)
    }

    private mutating func whole(_ x: Double, _ y: Double, per step: Double) -> (Int32, Int32) {
        restX -= x
        restY -= y
        let stepsX = (restX / step).rounded(.towardZero), stepsY = (restY / step).rounded(.towardZero)
        restX -= stepsX * step
        restY -= stepsY * step
        return (Int32(stepsX), Int32(stepsY))
    }
}

/// Where the picture and the pointer are, between the window on the Mac and the one the Host shows.
public enum PointerMap {
    /// The size in pixels to capture a window of `window` points at: what it has, shrunk to fit `view` (zero while unknown),
    /// even on both sides as 4:2:0 needs it.
    public static func pictureSize(window: CGSize, scale: Int, view: CGSize) -> CGSize {
        let width = window.width * CGFloat(scale), height = window.height * CGFloat(scale)
        var factor = 1.0
        if view.width > 0, view.height > 0 { factor = min(1, view.width / width, view.height / height) }
        func even(_ value: CGFloat) -> CGFloat { max(2, (value * factor / 2).rounded(.down) * 2) }
        return CGSize(width: even(width), height: even(height))
    }

    /// `x` and `y` are what the Host sends: pixels of the picture divided by the scale of `S`. The result is a point of the
    /// Mac's screen, inside the window.
    public static func point(x: Double, y: Double, showScale: Int, picture: CGSize, window: CGRect) -> CGPoint {
        let acrossX = x * Double(showScale) * window.width / picture.width
        let acrossY = y * Double(showScale) * window.height / picture.height
        return CGPoint(
            x: window.minX + min(max(acrossX, 0), window.width - 1),
            y: window.minY + min(max(acrossY, 0), window.height - 1))
    }
}
