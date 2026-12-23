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

    /// Why a window that was there is not shown at the moment.
    public enum Wait: Equatable, Sendable {
        case connection
        /// Connected again, but the Host's screen is locked.
        case unlock
    }

    public enum Event: Sendable {
        /// The Mac window has this size.
        case sized(Size)
        /// It has not changed for a moment.
        case settled
        /// The pictures have had this size, in the Host's logical pixels, for a moment.
        case pictured(Size)
        /// `take` or `resize` succeeded.
        case answered(Placement)
        case refused(HostRequestError)
        case streamClosed(reason: String)
        case connectionLost
        /// Connected, but the Host's screen is locked.
        case hostLocked
        /// Connected with both channels, and the Host's screen is not locked.
        case ready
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
        /// Dim the picture and say what it waits for, or show it again.
        case waiting(Wait?)
        /// The Mac window takes this size, as far as its screen allows.
        case follow(Size)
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
    private var waitingFor: Wait?
    /// Closed while a request was on its way: give it back once that is answered.
    private var giveWhenAnswered = false
    /// The size the Host last said the window has.
    private var placed: Size?
    /// The last size the application gave its window by itself, which the Mac window was asked to take.
    private var followed: Size?
    /// A new size was refused only because the Host's screen was locked.
    private var askAgain = false

    /// A window the Mac brings over.
    public init() {}

    /// A window that the Host opened on the canvas by itself. The caller opens its stream.
    public init(opened placement: Placement) {
        let size = Size(width: placement.width, height: placement.height, scale: placement.scale)
        view = size
        asked = size
        placed = size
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
        case .pictured(let size):
            return pictured(size)
        case .answered(let placement):
            return answered(placement)
        case .refused(let error):
            return refused(error)
        case .streamClosed(let reason):
            return streamClosed(reason)
        case .connectionLost:
            if phase == .active { return wait(for: .connection) }
            return phase == .waiting ? say(.connection) : []
        case .hostLocked:
            return phase == .waiting ? say(.unlock) : []
        case .ready:
            return ready()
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

    private mutating func ready() -> [Action] {
        // Not while an older request is unanswered: there is never more than one.
        guard !pending, let view else {
            if view == nil, phase == .waiting { phase = .active }
            return []
        }
        if phase == .waiting {
            phase = .active
            asked = view
            pending = true
            return [.take(view)]
        }
        guard phase == .active, askAgain else { return [] }
        askAgain = false
        asked = view
        pending = true
        return [.resize(view)]
    }

    /// A size other than the Host's last answer means that the application changed its window by itself. The Host places
    /// a window only when it is asked, so it is asked for a `resize` in every case. Spec section 8.1.
    private mutating func pictured(_ size: Size) -> [Action] {
        // While a size is on its way to the Host the pictures may be of either one.
        guard phase == .active, !pending, let view, view == asked, let placed, Self.differ(size, placed) else { return [] }
        if let followed, !Self.differ(size, followed) {
            // The Mac window took this size once and did not keep it, as under a tiling window manager. Moving it again
            // could go on for ever, so the Host only gets to place the window as it is.
            pending = true
            return [.resize(Size(width: size.width, height: size.height, scale: view.scale))]
        }
        followed = size
        // Also when the Mac window stays as it is, the settled size has to be asked for.
        asked = nil
        return [.follow(size), .settleLater]
    }

    /// Pixels round: one logical pixel is not a change.
    private static func differ(_ one: Size, _ other: Size) -> Bool {
        abs(one.width - other.width) > 1 || abs(one.height - other.height) > 1
    }

    private mutating func answered(_ placement: Placement) -> [Action] {
        pending = false
        if phase == .closed { return giveWhenAnswered ? [.give] : [] }
        // Also while waiting: when only the media channel dropped, the window is still on the canvas.
        taken = true
        guard phase == .active else { return [] }
        placed = Size(width: placement.width, height: placement.height, scale: placement.scale)
        askAgain = false
        var actions = say(nil)
        actions.append(streaming ? .updateStream(placement) : .openStream(placement))
        streaming = true
        if view != asked { actions.append(.settleLater) }
        return actions
    }

    private mutating func refused(_ error: HostRequestError) -> [Action] {
        pending = false
        // The Host may still do what it was asked after the Mac stopped waiting.
        if error.code == "timeout" { taken = true }
        if phase == .closed { return giveWhenAnswered && taken ? [.give] : [] }
        guard phase == .active else { return [] }
        switch error.code {
        case "disconnected", "timeout": return wait(for: .connection)
        case "not_found": return end()
        // The list that says the Host is locked can arrive after this answer.
        case "locked" where waitingFor != nil: return wait(for: .unlock)
        default:
            // A new window, or one that was coming back: say why it is not there.
            if !taken || waitingFor != nil {
                phase = .failed
                return [.showFailure(error.message)]
            }
            // A refused size leaves the window as it is, scaled into the view. A newer one may still be taken.
            askAgain = error.code == "locked"
            return view != asked ? [.settleLater] : []
        }
    }

    private mutating func streamClosed(_ reason: String) -> [Action] {
        guard streaming, phase != .closed else { return [] }
        switch reason {
        case "disconnected": return wait(for: .connection)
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

    private mutating func wait(for reason: Wait) -> [Action] {
        phase = .waiting
        asked = nil
        askAgain = false
        let actions: [Action] = streaming ? [.closeStream] : []
        streaming = false
        return actions + say(reason)
    }

    private mutating func say(_ reason: Wait?) -> [Action] {
        guard waitingFor != reason else { return [] }
        waitingFor = reason
        return [.waiting(reason)]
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
