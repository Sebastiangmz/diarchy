import AppKit
import DiarchyCore
import DiarchyWindowsCore

/// The band on the edge of the outermost screen on the Host's side that takes a drag of files (sections 6.2 and 6.4).
/// It is there only while files are dragged.
@MainActor
final class EdgePanel {
    static let width: CGFloat = 8

    /// What a drop on the edge gave.
    struct Drop {
        var urls: [URL]
        /// What hangs on the pointer on the Host.
        var picture: DragPicture
    }

    var onEnter: () -> Void = {}
    var onExit: () -> Void = {}
    var onDrop: (Drop) -> Void = { _ in }

    private var panel: NSPanel?

    func show(side: KVMSide) {
        guard let frame = Self.frame(side) else { return }
        if let panel {
            panel.setFrame(frame, display: true)
            return
        }
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.animationBehavior = .none
        // Said explicitly, the clear parts of the band take the drag too.
        panel.ignoresMouseEvents = false
        let band = BandView(side: side)
        band.owner = self
        band.registerForDraggedTypes([.fileURL, .diarchyDrag])
        panel.contentView = band
        let fades = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = fades ? 0 : 1
        panel.orderFrontRegardless()
        if fades {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                panel.animator().alphaValue = 1
            }
        }
        self.panel = panel
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }

    /// Where the edge of `side` lies, in the coordinates of the screens.
    static func frame(_ side: KVMSide) -> NSRect? {
        let screens = NSScreen.screens.map(\.frame)
        switch side {
        case .left:
            return screens.min { $0.minX < $1.minX }.map {
                NSRect(x: $0.minX, y: $0.minY, width: width, height: $0.height)
            }
        case .right:
            return screens.max { $0.maxX < $1.maxX }.map {
                NSRect(x: $0.maxX - width, y: $0.minY, width: width, height: $0.height)
            }
        case .top:
            return screens.max { $0.maxY < $1.maxY }.map {
                NSRect(x: $0.minX, y: $0.maxY - width, width: $0.width, height: width)
            }
        case .bottom:
            return screens.min { $0.minY < $1.minY }.map {
                NSRect(x: $0.minX, y: $0.minY, width: $0.width, height: width)
            }
        }
    }

    /// The icon of the first files and, for several, how many there are.
    static func picture(of urls: [URL], scale: CGFloat) -> DragPicture {
        let side = 64, pixels = side * Int(scale)
        guard
            let context = CGContext(
                data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return DragPicture(width: 0, height: 0, scale: 1, pixels: Data()) }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let shown = urls.prefix(3)
        let step: CGFloat = 6, icon = CGFloat(side) - step * CGFloat(shown.count - 1)
        for (index, url) in shown.enumerated().reversed() {
            NSWorkspace.shared.icon(forFile: url.path).draw(
                in: NSRect(x: step * CGFloat(index), y: step * CGFloat(index), width: icon, height: icon))
        }
        if urls.count > 1 { drawCount(urls.count, in: CGFloat(side)) }
        NSGraphicsContext.restoreGraphicsState()
        return DragPicture(
            width: UInt16(pixels), height: UInt16(pixels), scale: UInt8(scale),
            pixels: Data(bytes: context.data!, count: pixels * pixels * 4))
    }

    private static func drawCount(_ count: Int, in side: CGFloat) {
        let text = NSAttributedString(
            string: count.formatted(),
            attributes: [.font: NSFont.boldSystemFont(ofSize: 13), .foregroundColor: NSColor.white])
        let size = text.size()
        let badge = NSRect(x: side - max(22, size.width + 10), y: 0, width: max(22, size.width + 10), height: 22)
        NSColor.systemRed.setFill()
        NSBezierPath(roundedRect: badge, xRadius: 11, yRadius: 11).fill()
        text.draw(at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2))
    }
}

/// The soft band in the accent colour, and the destination of the drag.
private final class BandView: NSView {
    weak var owner: EdgePanel?
    private let side: KVMSide
    private var over = false {
        didSet { needsDisplay = true }
    }

    init(side: KVMSide) {
        self.side = side
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let accent = NSColor.controlAccentColor
        // Strongest on the edge itself, fading inwards. The angle points from the first colour to the second.
        let angle: CGFloat =
            switch side {
            case .left: 0
            case .right: 180
            case .bottom: 90
            case .top: 270
            }
        NSGradient(starting: accent.withAlphaComponent(over ? 0.95 : 0.6), ending: accent.withAlphaComponent(over ? 0.45 : 0.1))?
            .draw(in: bounds, angle: angle)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        over = true
        owner?.onEnter()
        return operation(for: sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { operation(for: sender) }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        over = false
        owner?.onExit()
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
        // The Host's files that are still arriving have no address yet, and go back all the same.
        let own = sender.draggingPasteboard.availableType(from: [.diarchyDrag]) != nil
        guard !urls.isEmpty || own, let owner else { return false }
        let scale = min(max(window?.backingScaleFactor ?? 2, 1), 2).rounded()
        owner.onDrop(EdgePanel.Drop(urls: urls, picture: EdgePanel.picture(of: urls, scale: scale)))
        return true
    }

    /// Never a move: the originals stay where they are.
    private func operation(for sender: any NSDraggingInfo) -> NSDragOperation {
        sender.draggingSourceOperationMask.contains(.copy) ? .copy : sender.draggingSourceOperationMask.intersection(.generic)
    }
}
