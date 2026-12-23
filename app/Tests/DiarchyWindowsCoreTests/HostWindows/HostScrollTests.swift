import DiarchyWindowsCore
import Testing

struct HostScrollTests {
    private static func finger(_ dx: Double, _ dy: Double) -> WheelMotion { WheelMotion(dx: dx, dy: dy, source: .finger) }
    private static let lifted = WheelMotion(dx: 0, dy: 0, source: .fingersLifted)

    /// The Host counts down and right as positive, macOS up and left.
    @Test func aTrackpadMovesThePictureTheSameWayAsOnTheMac() {
        var scroll = HostScroll()
        #expect(scroll.trackpad(dx: 0, dy: 0, phase: .began, momentum: .idle) == [])
        #expect(scroll.trackpad(dx: 2, dy: -7.5, phase: .changed, momentum: .idle) == [Self.finger(-2, 7.5)])
    }

    /// The momentum that macOS adds is part of the same gesture: an early "lifted" would add the Host's own momentum to it.
    @Test func theFingersLiftOnceWhenTheMomentumEnds() {
        var scroll = HostScroll()
        _ = scroll.trackpad(dx: 0, dy: -9, phase: .changed, momentum: .idle)
        #expect(scroll.trackpad(dx: 0, dy: 0, phase: .ended, momentum: .idle) == [])
        #expect(scroll.liftPending)
        #expect(scroll.trackpad(dx: 0, dy: -8, phase: .idle, momentum: .began) == [Self.finger(0, 8)])
        #expect(!scroll.liftPending)
        #expect(scroll.lift() == nil)
        #expect(scroll.trackpad(dx: 0, dy: -1, phase: .idle, momentum: .changed) == [Self.finger(0, 1)])
        #expect(scroll.trackpad(dx: 0, dy: 0, phase: .idle, momentum: .ended) == [Self.lifted])
    }

    @Test func withoutMomentumTheFingersLiftAfterTheWait() {
        var scroll = HostScroll()
        _ = scroll.trackpad(dx: 0, dy: -3, phase: .changed, momentum: .idle)
        _ = scroll.trackpad(dx: 0, dy: 0, phase: .ended, momentum: .idle)
        #expect(scroll.lift() == Self.lifted)
        #expect(scroll.lift() == nil)
    }

    @Test(arguments: [
        (1.0, -1), (0.1, -1), (-1.0, 1), (9.0, -3), (-30.0, 10),
    ])
    func aWheelTurnsNotches(_ delta: Double, _ notches: Int) {
        var scroll = HostScroll()
        #expect(
            scroll.wheel(dx: 0, dy: delta, shift: false)
                == WheelMotion(dx: 0, dy: Double(notches * 15), stepsY: notches * 120, source: .wheel))
    }

    /// macOS turns a wheel with Shift into horizontal scrolling; the Host's application does that itself.
    @Test func shiftWheelStaysVerticalForTheHost() {
        var scroll = HostScroll()
        #expect(scroll.wheel(dx: 1, dy: 0, shift: true) == WheelMotion(dx: 0, dy: -15, stepsY: -120, source: .wheel))
        #expect(scroll.wheel(dx: 1, dy: 0, shift: false) == WheelMotion(dx: -15, dy: 0, stepsX: -120, source: .wheel))
        #expect(scroll.wheel(dx: 0, dy: 0, shift: false) == nil)
    }
}
