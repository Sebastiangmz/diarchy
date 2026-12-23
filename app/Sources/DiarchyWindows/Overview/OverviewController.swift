import AppKit
import DiarchyWindowsCore
import SwiftUI

/// The overview: one panel over the screen under the pointer with the windows of both computers.
@MainActor
final class OverviewController {
    /// Room above the areas for the filter and under them for the permission line.
    private static let top: CGFloat = 56
    private static let bottom: CGFloat = 40
    private static let side: CGFloat = 16

    var hostSide: Side {
        get { model.hostSide }
        set { model.hostSide = newValue }
    }
    var kvm: Bool {
        get { model.kvm }
        set { model.kvm = newValue }
    }

    var isVisible: Bool { panel.isVisible }
    var onHide: (() -> Void)?

    private let model: OverviewModel
    private let images = OverviewImages()
    private let panel = OverviewPanel()

    init(session: any HostSession, mac: any MacWindowSource, presenter: any HostWindowPresenter, pointer: any HostPointer) {
        model = OverviewModel(session: session, mac: mac, presenter: presenter, pointer: pointer)
        model.onDismiss = { [weak self] in self?.hide() }
        panel.onDismiss = { [weak self] in self?.hide() }
        panel.show(
            OverviewView(
                model: model, images: images, keepingPanel: { [panel] in panel.keepingTheKeyboard($0) },
                dismiss: { [weak self] in self?.hide() }))
        // The first layout of a process loads SwiftUI, fonts and symbols: done now, the first opening is not late.
        if let screen = NSScreen.main {
            arrange(for: screen)
            model.open()
            panel.contentView?.layoutSubtreeIfNeeded()
            model.close()
        }
    }

    func toggle() {
        if panel.isVisible {
            hide()
        } else {
            show()
        }
    }

    private func show() {
        let mouse = NSEvent.mouseLocation
        let pointed = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
        guard let screen = pointed ?? NSScreen.main else { return }
        arrange(for: screen)
        model.open()
        images.keep(only: model.cards(on: .mac) + model.cards(on: .host))
        // Drawn before it is shown: the first frame already has the windows.
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.present()
    }

    private func arrange(for screen: NSScreen) {
        panel.setFrame(screen.frame, display: false)
        // The panel covers the menu bar and the notch; nothing of it may sit under them.
        let inset = max(screen.safeAreaInsets.top, NSStatusBar.system.thickness)
        model.scale = screen.backingScaleFactor
        model.bounds = CGRect(
            x: Self.side, y: inset + Self.top, width: screen.frame.width - 2 * Self.side,
            height: screen.frame.height - inset - Self.top - Self.bottom)
    }

    private func hide() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        model.close()
        onHide?()
    }
}
