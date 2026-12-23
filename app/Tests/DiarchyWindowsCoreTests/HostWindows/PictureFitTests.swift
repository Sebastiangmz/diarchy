import CoreGraphics
import DiarchyWindowsCore
import Testing

struct PictureFitTests {
    /// The view is wider than the picture, as while a new size is on its way: black bars left and right.
    @Test func pointsAreCountedInThePictureNotInTheView() {
        let fit = PictureFit(window: CGSize(width: 400, height: 300), view: CGSize(width: 1000, height: 600))
        #expect(fit.rect == CGRect(x: 100, y: 0, width: 800, height: 600))
        #expect(fit.windowPoint(CGPoint(x: 500, y: 300)) == CGPoint(x: 200, y: 150))
        #expect(fit.windowPoint(CGPoint(x: 100, y: 0)) == CGPoint(x: 0, y: 0))
    }

    /// A drag that leaves the picture stays at its edge.
    @Test func pointsOutsideTheWindowStayAtItsEdge() {
        let fit = PictureFit(window: CGSize(width: 400, height: 300), view: CGSize(width: 400, height: 500))
        #expect(!fit.rect.contains(CGPoint(x: 10, y: 50)))
        #expect(fit.windowPoint(CGPoint(x: -20, y: 50)) == CGPoint(x: 0, y: 0))
        #expect(fit.windowPoint(CGPoint(x: 900, y: 900)) == CGPoint(x: 400, y: 300))
    }
}
