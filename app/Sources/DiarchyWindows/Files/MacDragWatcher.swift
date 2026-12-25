import AppKit

/// Sees a drag of files begin and end anywhere on this Mac: the drag pasteboard changed since the press and has file
/// addresses. Needs no permission, so that files left at the edge cross without Accessibility too.
@MainActor
final class MacDragWatcher {
    private let onBegan: @MainActor () -> Void
    private let onEnded: @MainActor () -> Void
    private var monitor: Any?
    /// The change count of the drag pasteboard at the press; `nil` while the button is up.
    private var pressed: Int?
    private var dragging = false
    private var ending: Task<Void, Never>?

    init(onBegan: @escaping @MainActor () -> Void, onEnded: @escaping @MainActor () -> Void) {
        self.onBegan = onBegan
        self.onEnded = onEnded
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
            [weak self] event in
            MainActor.assumeIsolated { self?.saw(event) }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        ending?.cancel()
        pressed = nil
        dragging = false
    }

    private func saw(_ event: NSEvent) {
        if let posted = event.cgEvent, EdgePointer.posted(posted) { return }
        switch event.type {
        case .leftMouseDown:
            pressed = NSPasteboard(name: .drag).changeCount
            dragging = false
        case .leftMouseDragged:
            guard !dragging, let pressed else { return }
            let pasteboard = NSPasteboard(name: .drag)
            guard pasteboard.changeCount != pressed, let types = pasteboard.types, types.contains(.fileURL),
                // Diarchy's own drags report themselves.
                !types.contains(.diarchyDrag)
            else { return }
            dragging = true
            ending?.cancel()
            onBegan()
        case .leftMouseUp:
            pressed = nil
            guard dragging else { return }
            dragging = false
            // The drop that the release makes comes first.
            ending = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                self?.onEnded()
            }
        default:
            break
        }
    }
}
