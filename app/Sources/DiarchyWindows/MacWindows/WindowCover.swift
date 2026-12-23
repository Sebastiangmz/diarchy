import AppKit
import DiarchyWindowsCore
import SwiftUI

/// The card over a sent window: on the Mac its place stays, and what happens in it shows on the Host only.
///
/// macOS has no way to hide a window that goes on drawing. A minimised one stands still, and one moved off the screen opens
/// its menus where the Host does not see them.
@MainActor
final class WindowCover {
    private let window: CGWindowID
    private let panel: NSPanel
    private var state = SentWindowCover()
    private var timer: Timer?

    init(over window: MacWindow, bringBack: @escaping @MainActor () -> Void) {
        self.window = window.id
        panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // An application whose window is under an opaque one is told that nobody sees it, and may stop drawing.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        // macOS shows no hideable window of a hidden application.
        panel.canHide = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        // Not a window to tile: window managers go by this.
        panel.setAccessibilitySubrole(.unknown)
        let icon = NSRunningApplication(processIdentifier: window.pid)?.icon
        let content = CardHost(rootView: CoverCard(app: window.app, icon: icon, bringBack: bringBack))
        content.sizingOptions = []
        panel.contentView = content
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.follow() }
        }
        timer.tolerance = 0.005
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        follow()
    }

    func close() {
        timer?.invalidate()
        timer = nil
        panel.close()
    }

    func hostRaises() {
        state.hostRaises(now: now)
        follow()
    }

    func host(shows: Bool) {
        state.host(shows: shows, now: now)
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func follow() {
        let place = state.place(
            card: CGWindowID(panel.windowNumber), window: WindowList.entry(of: window),
            attached: WindowList.attached(to: window), above: WindowList.inFront(of: window), now: now)
        guard let place else { return panel.orderOut(nil) }
        let frame = Self.cocoa(place.frame)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        // One over the level on which HyprMac shows its copy of a floating window.
        let level = place.floats ? NSWindow.Level(NSWindow.Level.floating.rawValue + 1) : .normal
        guard !place.inOrder || panel.level != level else { return }
        panel.level = level
        if place.floats { panel.orderFrontRegardless() } else { panel.order(.above, relativeTo: Int(place.over)) }
    }

    /// AppKit counts from the bottom left of the main screen.
    private static func cocoa(_ frame: CGRect) -> CGRect {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
    }

    /// Its button works with the first click: the panel never becomes the key window.
    private final class CardHost: NSHostingView<CoverCard> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}

private struct CoverCard: View {
    let app: String
    let icon: NSImage?
    let bringBack: @MainActor () -> Void

    var body: some View {
        ViewThatFits {
            VStack(spacing: 10) {
                picture(64)
                VStack(spacing: 2) {
                    Text(app).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                    Text("Shown on the host").font(.system(size: 13)).foregroundStyle(.secondary)
                }
                button.controlSize(.large).padding(.top, 6)
            }
            .padding(16)
            HStack(spacing: 8) {
                picture(24)
                button
            }
            button.controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: Computer.mac.corner))
    }

    private var button: some View {
        Button("Bring Back", action: bringBack).help("Stop showing \(app) on the host")
    }

    @ViewBuilder private func picture(_ side: CGFloat) -> some View {
        if let icon { Image(nsImage: icon).resizable().frame(width: side, height: side) }
    }
}
