import CoreGraphics
import DiarchyWindowsCore
import Testing

struct MacInputRulesTests {
    @Test func clicksAreCountedWithinTheIntervalAndPlace() {
        var clicks = ClickCounter(interval: 0.5)
        let place = CGPoint(x: 100, y: 100)
        #expect(clicks.press(button: 272, at: place, time: 1) == 1)
        #expect(clicks.press(button: 272, at: CGPoint(x: 102, y: 101), time: 1.2) == 2)
        #expect(clicks.press(button: 272, at: place, time: 1.4) == 3)
        #expect(clicks.count == 3)
        #expect(clicks.press(button: 272, at: place, time: 2.5) == 1, "too late")
        #expect(clicks.press(button: 273, at: place, time: 2.6) == 1, "another button")
        #expect(clicks.press(button: 273, at: CGPoint(x: 140, y: 100), time: 2.7) == 1, "another place")
    }

    /// The protocol counts right and down as positive; macOS counts up and left.
    @Test func aWheelNotchIsOneLine() {
        var scroll = ScrollTranslator()
        let down = scroll.events(for: WheelMotion(dx: 0, dy: 15, stepsX: 0, stepsY: 120, source: .wheel))
        #expect(down == [MacScroll(lines: true, x: 0, y: -1, phase: .wheel)])
        let left = scroll.events(for: WheelMotion(dx: -30, dy: 0, stepsX: -240, stepsY: 0, source: .wheel))
        #expect(left == [MacScroll(lines: true, x: 2, y: 0, phase: .wheel)])
    }

    @Test func partsOfANotchAddUp() {
        var scroll = ScrollTranslator()
        let part = WheelMotion(dx: 0, dy: 3.75, stepsX: 0, stepsY: 30, source: .wheel)
        #expect((0..<3).flatMap { _ in scroll.events(for: part) }.isEmpty)
        #expect(scroll.events(for: part) == [MacScroll(lines: true, x: 0, y: -1, phase: .wheel)])
    }

    @Test func fingersScrollByPixelsInPhases() {
        var scroll = ScrollTranslator()
        let motion = WheelMotion(dx: 0, dy: -0.6, source: .finger)
        #expect(scroll.events(for: motion) == [MacScroll(lines: false, x: 0, y: 0, phase: .began)])
        #expect(scroll.events(for: motion) == [MacScroll(lines: false, x: 0, y: 1, phase: .changed)])
        let lifted = WheelMotion(dx: 0, dy: 0, source: .fingersLifted)
        #expect(scroll.events(for: lifted) == [MacScroll(lines: false, x: 0, y: 0, phase: .ended)])
        #expect(scroll.events(for: lifted).isEmpty)
        #expect(scroll.end() == nil)
    }

    @Test func anOpenGestureIsEnded() {
        var scroll = ScrollTranslator()
        _ = scroll.events(for: WheelMotion(dx: 5, dy: 0, source: .finger))
        #expect(scroll.end() == MacScroll(lines: false, x: 0, y: 0, phase: .ended))
    }

    /// The Host counts in the pixels of the picture divided by the scale of `S`, whatever the Mac had to shrink.
    @Test(arguments: [(1600, 1.0), (800, 2.0)])
    func thePointerFollowsThePicture(pictureWidth: Int, factor: Double) {
        let window = CGRect(x: 100, y: 50, width: 800, height: 600)
        let point = PointerMap.point(
            x: 100 / factor, y: 40 / factor, showScale: 2, picture: CGSize(width: pictureWidth, height: pictureWidth * 3 / 4),
            window: window)
        #expect(point == CGPoint(x: 200, y: 90))
    }

    @Test func thePointerStaysInsideTheWindow() {
        let window = CGRect(x: 100, y: 50, width: 800, height: 600)
        let picture = CGSize(width: 800, height: 600)
        let outside = PointerMap.point(x: 4000, y: -20, showScale: 1, picture: picture, window: window)
        #expect(window.contains(outside))
    }

    @Test(arguments: [
        (CGSize(width: 801, height: 601), 2, CGSize.zero, CGSize(width: 1602, height: 1202)),
        (CGSize(width: 801, height: 601), 1, CGSize.zero, CGSize(width: 800, height: 600)),
        (CGSize(width: 800, height: 600), 2, CGSize(width: 800, height: 800), CGSize(width: 800, height: 600)),
        (CGSize(width: 800, height: 600), 2, CGSize(width: 4000, height: 4000), CGSize(width: 1600, height: 1200)),
        (CGSize(width: 800, height: 600), 2, CGSize(width: 3000, height: 301), CGSize(width: 400, height: 300)),
    ])
    func thePictureFitsTheViewInEvenPixels(window: CGSize, scale: Int, view: CGSize, expected: CGSize) {
        #expect(PointerMap.pictureSize(window: window, scale: scale, view: view) == expected)
    }
}
