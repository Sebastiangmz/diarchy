import AppKit
import SwiftUI

/// A borderless panel over everything, full-screen applications included, that takes the keyboard without bringing its
/// application forward: after Escape the user is where they were.
final class OverviewPanel: NSPanel {
    var onDismiss: (() -> Void)?

    private let backdrop = NSVisualEffectView()
    private var keepsOpen = false

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        // Light text on a dark ground whatever the system is set to: the pictures of the windows are the light in it.
        appearance = NSAppearance(named: .darkAqua)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        // macOS shows no hideable window of a hidden application.
        canHide = false
        animationBehavior = .none
        backdrop.material = .fullScreenUI
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        contentView = backdrop
    }

    override var canBecomeKey: Bool { true }

    func show(_ view: some View) {
        let content = NSHostingView(rootView: view)
        content.sizingOptions = []
        content.frame = backdrop.bounds
        content.autoresizingMask = [.width, .height]
        backdrop.addSubview(content)
    }

    func present() {
        let fades = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        alphaValue = fades ? 0.4 : 1
        makeKeyAndOrderFront(nil)
        orderFrontRegardless()
        guard fades else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.08
            animator().alphaValue = 1
        }
    }

    /// Passing a window opens or changes windows that may take the keyboard; the overview stays for the next one.
    func keepingTheKeyboard(_ work: () -> Void) {
        keepsOpen = true
        work()
        if isVisible { makeKey() }
        keepsOpen = false
    }

    override func resignKey() {
        super.resignKey()
        if !keepsOpen, isVisible { onDismiss?() }
    }

    /// Escape while the filter does not have the keyboard.
    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }
}
