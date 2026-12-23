import AppKit
import DiarchyWindowsCore
import SwiftUI

/// The search field that always has the keyboard: typing filters, arrows and Return work on the cards. A system field, so
/// that dead keys and input methods work as everywhere.
struct FilterField: NSViewRepresentable {
    let model: OverviewModel
    let dismiss: () -> Void

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.placeholderString = "Type to filter windows"
        field.setAccessibilityLabel("Filter windows")
        field.controlSize = .large
        field.font = .systemFont(ofSize: NSFont.systemFontSize(for: .large))
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        // An input method composing a character owns the text until it is done.
        if field.stringValue != model.filter, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = model.filter
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Field: NSSearchField {
        private var observer: (any NSObjectProtocol)?

        /// Takes the keyboard each time the panel gets it.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = window.map { window in
                NotificationCenter.default.addObserver(
                    forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.takeKeyboard() }
                }
            }
            // The first time, SwiftUI adds the field after the panel already has the keyboard.
            if window?.isKeyWindow == true { DispatchQueue.main.async { [weak self] in self?.takeKeyboard() } }
        }

        private func takeKeyboard() {
            if currentEditor() == nil { window?.makeFirstResponder(self) }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: FilterField

        init(_ parent: FilterField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.model.filter = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            let model = parent.model
            switch command {
            case #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.insertBacktab(_:)): model.move(.left)
            case #selector(NSResponder.moveRight(_:)), #selector(NSResponder.insertTab(_:)): model.move(.right)
            case #selector(NSResponder.moveUp(_:)): model.move(.up)
            case #selector(NSResponder.moveDown(_:)): model.move(.down)
            case #selector(NSResponder.insertNewline(_:)): model.activateSelection()
            case #selector(NSResponder.cancelOperation(_:)): parent.dismiss()
            default: return false
            }
            return true
        }
    }
}
