import CoreGraphics

/// Where the picture of a window lies in a view that shows it with its proportions, both with the origin at the top left.
public struct PictureFit: Equatable, Sendable {
    /// The picture in the view.
    public let rect: CGRect
    private let window: CGSize

    /// `window` in the Host's logical pixels.
    public init(window: CGSize, view: CGSize) {
        self.window = window
        let scale = min(view.width / max(window.width, 1), view.height / max(window.height, 1))
        let size = CGSize(width: window.width * scale, height: window.height * scale)
        rect = CGRect(
            x: (view.width - size.width) / 2, y: (view.height - size.height) / 2, width: size.width, height: size.height)
    }

    /// The Host's position for a point of the view; a point outside the picture stays at its edge.
    public func windowPoint(_ point: CGPoint) -> CGPoint {
        guard rect.width > 0, rect.height > 0 else { return .zero }
        let x = (point.x - rect.minX) * window.width / rect.width
        let y = (point.y - rect.minY) * window.height / rect.height
        return CGPoint(x: min(max(x, 0), window.width), y: min(max(y, 0), window.height))
    }
}
