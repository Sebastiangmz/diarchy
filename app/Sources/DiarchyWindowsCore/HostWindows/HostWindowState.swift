/// One Host window on the Mac: what was asked of the Host, what it answered, and what the Mac window does next. Events go
/// in, actions come out; the caller does them in order. Spec sections 8.1 and 9.
public struct HostWindowState: Sendable {
    /// The content of the Mac window, in points.
    public struct Size: Equatable, Sendable {
        public var width: Int
        public var height: Int
        public var scale: Int

        public init(width: Int, height: Int, scale: Int) {
            self.width = width
            self.height = height
            self.scale = scale
        }
    }

    public enum Event: Sendable {
        /// The Mac window has this size.
        case sized(Size)
        /// It has not changed for a moment.
        case settled
        /// `take` or `resize` succeeded.
        case answered(Placement)
        case refused(HostRequestError)
        case streamClosed(reason: String)
        case connectionLost
        /// Connected again, with both channels.
        case connectionRestored
        /// The Host's window closed or left the canvas.
        case gone
        case closedByUser
    }

    public enum Action: Equatable, Sendable {
        /// Start, or start again, the wait after which `settled` is due.
        case settleLater
        case take(Size)
        case resize(Size)
        case openStream(Placement)
        case updateStream(Placement)
        case closeStream
        /// Give the window back to the Host.
        case give
        /// Dim the picture, or show it again.
        case reconnecting(Bool)
        case showFailure(String)
        case close
    }

    private enum Phase {
        case active
        /// Until the connection is back.
        case waiting
        case failed
        case closed
    }

    private var phase = Phase.active
    private var view: Size?
    private var asked: Size?
    /// A `take` or `resize` is not answered yet; there is never more than one.
    private var pending = false
    /// The Host may have it on the canvas.
    private var taken = false
    private var streaming = false
    private var dimmed = false
    /// Closed while a request was on its way: give it back once that is answered.
    private var giveWhenAnswered = false

    /// A window the Mac brings over.
    public init() {}

    /// A window that the Host opened on the canvas by itself. The caller opens its stream.
    public init(opened placement: Placement) {
        let size = Size(width: placement.width, height: placement.height, scale: placement.scale)
        view = size
        asked = size
        taken = true
        streaming = true
    }

    public mutating func handle(_ event: Event) -> [Action] {
        switch event {
        case .sized(let size):
            guard phase == .active || phase == .waiting, size != view else { return [] }
            view = size
            return phase == .active ? [.settleLater] : []
        case .settled:
            guard phase == .active, !pending, let view, view != asked else { return [] }
            asked = view
            pending = true
            return [taken ? .resize(view) : .take(view)]
        case .answered(let placement):
            return answered(placement)
        case .refused(let error):
            return refused(error)
        case .streamClosed(let reason):
            return streamClosed(reason)
        case .connectionLost:
            return phase == .active ? wait() : []
        case .connectionRestored:
            guard phase == .waiting else { return [] }
            phase = .active
            guard let view else { return [] }
            asked = view
            pending = true
            return [.take(view)]
        case .gone:
            giveWhenAnswered = false
            return phase == .closed ? [] : end()
        case .closedByUser:
            guard phase != .closed else { return [] }
            phase = .closed
            var actions: [Action] = streaming ? [.closeStream] : []
            if pending { giveWhenAnswered = true } else if taken { actions.append(.give) }
            streaming = false
            return actions + [.close]
        }
    }

    private mutating func answered(_ placement: Placement) -> [Action] {
        pending = false
        if phase == .closed { return giveWhenAnswered ? [.give] : [] }
        // While waiting, the answer is of the lost connection; the Host gave the window back when it went.
        guard phase != .waiting else { return [] }
        taken = true
        guard phase == .active else { return [] }
        var actions: [Action] = []
        if dimmed {
            dimmed = false
            actions.append(.reconnecting(false))
        }
        actions.append(streaming ? .updateStream(placement) : .openStream(placement))
        streaming = true
        if view != asked { actions.append(.settleLater) }
        return actions
    }

    private mutating func refused(_ error: HostRequestError) -> [Action] {
        pending = false
        if phase == .closed { return giveWhenAnswered && taken ? [.give] : [] }
        guard phase == .active else { return [] }
        switch error.code {
        case "disconnected", "timeout": return wait()
        case "not_found": return end()
        default:
            // A size that was refused leaves the window as it is, scaled into the view.
            if taken, !dimmed { return [] }
            phase = .failed
            return [.showFailure(error.message)]
        }
    }

    private mutating func streamClosed(_ reason: String) -> [Action] {
        guard streaming, phase != .closed else { return [] }
        switch reason {
        case "disconnected": return wait()
        case "closed":
            streaming = false
            // The engine also says this when it merely does not find the window. Giving back one that is gone does no
            // harm, keeping one that is still there would leave it on the canvas: the same as closing it here.
            return handle(.closedByUser)
        default:
            streaming = false
            phase = .failed
            return [.showFailure(reason)]
        }
    }

    private mutating func wait() -> [Action] {
        phase = .waiting
        asked = nil
        var actions: [Action] = []
        if streaming {
            streaming = false
            actions.append(.closeStream)
        }
        if !dimmed {
            dimmed = true
            actions.append(.reconnecting(true))
        }
        return actions
    }

    /// The window is not on the canvas any more: nothing to give back.
    private mutating func end() -> [Action] {
        phase = .closed
        taken = false
        let actions: [Action] = streaming ? [.closeStream, .close] : [.close]
        streaming = false
        return actions
    }
}
