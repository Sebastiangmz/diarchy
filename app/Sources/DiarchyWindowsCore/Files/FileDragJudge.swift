/// Decides what happens with a drag of files at the edge: sections 6.2 to 6.4 of the spec, and the rows of section 9
/// that concern the hand. A stream number tells the direction of a transfer: odd from this Mac, even from the Host.
///
/// The judge also hears of each carried offer that this Mac made, as `.message(.offer(.carry), stream:)` with the number
/// that was used: that is how it learns which transfer the crossing timer and `back` are about.
public struct FileDragJudge: Sendable, Hashable {
    /// The drag with files that runs on the Mac.
    private struct MacDrag: Sendable, Hashable {
        /// The transfer that Diarchy started it for.
        var own: UInt32?
        /// `postRelease` was asked, so the drop at the edge is Diarchy's doing.
        var released = false
        /// The hand let go by itself.
        var letGo = false
    }

    /// The transfer that is on its way over the edge with the hand.
    private struct Carry: Sendable, Hashable {
        enum Step: Sendable {
            /// To the Host; 500 ms have not passed yet.
            case crossing
            /// On the Host; a movement that reaches the Mac says that it never got there.
            case carried
            /// From the Host, which has not ended its drag yet.
            case awaitingHost
            /// The pointer is being pushed back to the Mac.
            case returning
            /// The Mac's drag was asked for and has not begun.
            case starting
        }

        /// `nil` until the judge heard the number of its own offer.
        var stream: UInt32?
        var step: Step
        /// All of the Host's files are here.
        var whole = false
    }

    /// A drag of the Host's files that runs on the Mac.
    private struct Dragged: Sendable, Hashable {
        /// All files were here when it began, so it carries all their addresses.
        var whole: Bool
        /// The hand let go: it did not end by Escape.
        var released = false
    }

    private var kvm = false
    private var canControl = false
    private var connected = false
    /// The hand holds the left button, and the Host is where it does.
    private var handOnHost = false
    /// The Host was told that the hand holds the button.
    private var toldDown = false
    private var edgeShown = false
    private var drag: MacDrag?
    private var carry: Carry?
    /// The drags of the Host's files that have not ended.
    private var dragged: [UInt32: Dragged] = [:]

    public init() {}

    private var canCarry: Bool { kvm && canControl && connected }

    private static func isFromHost(_ stream: UInt32) -> Bool { stream % 2 == 0 }

    public mutating func answer(_ event: FileDragEvent) -> [FileDragAction] {
        var actions: [FileDragAction] = []
        switch event {
        case .conditions(let kvm, let canControl, let connected):
            conditionsChanged(kvm: kvm, canControl: canControl, connected: connected, &actions)
        case .macDrag(let began, let own):
            if began { dragBegan(own: own, &actions) } else { dragOver(&actions) }
        case .atEdge(let there):
            atEdge(there, &actions)
        case .droppedAtEdge:
            droppedAtEdge(&actions)
        case .handDown(let onHost):
            tellHandUp(&actions)
            handOnHost = onHost
            if onHost, connected { tellHandDown(&actions) }
        case .handUp:
            handUp(&actions)
        case .pointerOnMac:
            pointerOnMac(&actions)
        case .timer(let timer):
            expired(timer, &actions)
        case .message(let message, let stream):
            heard(message, stream, &actions)
        case .dragEnded(let stream, let taken, let askedForFiles, let justBegun):
            dragEnded(stream, taken: taken, askedForFiles: askedForFiles, justBegun: justBegun, &actions)
        case .arrivalComplete(let stream):
            if carry?.stream == stream { carry?.whole = true }
        }
        return actions
    }

    private mutating func conditionsChanged(
        kvm: Bool, canControl: Bool, connected: Bool, _ actions: inout [FileDragAction]
    ) {
        let kvmEnded = self.kvm && !kvm
        self.kvm = kvm
        self.canControl = canControl
        self.connected = connected
        guard connected else {
            // Transfers do not survive the connection, and the Host forgets the hand with it.
            if let stream = carry?.stream { actions.append(.tellStop(stream: stream)) }
            actions += dragged.keys.sorted().map { .tellStop(stream: $0) }
            dragged = [:]
            endCarry(&actions)
            toldDown = false
            hideEdge(&actions)
            return
        }
        actions.append(.tellSettings(carry: kvm && canControl))
        if kvmEnded { cancelCarry(&actions) }
        if drag != nil { showEdge(&actions) }
    }

    /// Without KVM there is no way across any more.
    private mutating func cancelCarry(_ actions: inout [FileDragAction]) {
        handOnHost = false
        if let carry, let stream = carry.stream {
            switch carry.step {
            case .crossing, .carried: actions.append(.tellStop(stream: stream))
            case .awaitingHost, .returning, .starting:
                // This Mac's files that were on their way back stay here without a word.
                if Self.isFromHost(stream) {
                    actions += [.tellResult(stream: stream, .cancelled), .discard(stream: stream)]
                }
            }
        }
        endCarry(&actions)
        tellHandUp(&actions)
    }

    private mutating func dragBegan(own: UInt32?, _ actions: inout [FileDragAction]) {
        // The button is still down after the posted release, and a program may begin its drag a second time with it.
        // While the hand holds the button on the Host, no drag of this Mac's own is one.
        if own == nil, handOnHost { return }
        if let carry, carry.step == .starting, carry.stream == own, let own {
            if Self.isFromHost(own) { dragged[own] = Dragged(whole: carry.whole) }
            self.carry = nil
        }
        drag = MacDrag(own: own)
        if connected { showEdge(&actions) }
    }

    private mutating func dragOver(_ actions: inout [FileDragAction]) {
        drag = nil
        hideEdge(&actions)
    }

    private mutating func atEdge(_ there: Bool, _ actions: inout [FileDragAction]) {
        guard var drag else { return }
        guard there else {
            // A release that did not end the drag is asked for again when it comes back.
            self.drag?.released = false
            return
        }
        guard !drag.released, !drag.letGo, canCarry else { return }
        // The Host's files go back only while their drag runs.
        if let own = drag.own, Self.isFromHost(own), dragged[own] == nil { return }
        drag.released = true
        self.drag = drag
        actions.append(.postRelease)
    }

    private mutating func droppedAtEdge(_ actions: inout [FileDragAction]) {
        let drag = drag
        dragOver(&actions)
        let byDiarchy = drag.map { $0.released && !$0.letGo } ?? false
        if let own = drag?.own, Self.isFromHost(own) {
            guard dragged.removeValue(forKey: own) != nil else { return }
            if byDiarchy, canCarry {
                actions += [.tellBack(stream: own), .discard(stream: own), .crossToHost]
            } else {
                // Let go at this edge: they stay where they came from.
                actions += [.tellResult(stream: own, .cancelled), .discard(stream: own)]
            }
            return
        }
        abandonCarry(&actions)
        guard byDiarchy, canCarry else {
            actions.append(.offer(.folder))
            return
        }
        // From here on the hand holds the button on the Host. It is told first, or the Host would take the files for
        // files that were let go at its edge.
        handOnHost = true
        tellHandDown(&actions)
        actions += [.offer(.carry), .crossToHost, .start(.crossing)]
        carry = Carry(stream: nil, step: .crossing)
    }

    private mutating func handUp(_ actions: inout [FileDragAction]) {
        handOnHost = false
        tellHandUp(&actions)
        drag?.letGo = true
        for stream in dragged.keys { dragged[stream]?.released = true }
        // A drag that runs on the Mac ends by itself; before that, the user let go at the Host's edge.
        abandonCarry(&actions)
    }

    private mutating func pointerOnMac(_ actions: inout [FileDragAction]) {
        guard let carry, let stream = carry.stream else { return }
        switch carry.step {
        case .carried:
            // Lan Mouse did not take the pointer.
            actions.append(.tellStop(stream: stream))
            endCarry(&actions)
            handOnHost = false
            tellHandUp(&actions)
            actions.append(.offerAgainToFolder(stream: stream))
        case .returning:
            actions += [
                .stopPushing, .watchPointer(false), .cancel(.returning),
                .startDrag(stream: stream, originals: !Self.isFromHost(stream)),
            ]
            self.carry?.step = .starting
        case .crossing, .awaitingHost, .starting:
            break
        }
    }

    private mutating func expired(_ timer: FileDragTimer, _ actions: inout [FileDragAction]) {
        switch (timer, carry?.step) {
        case (.crossing, .crossing):
            carry?.step = .carried
            actions.append(.watchPointer(true))
        case (.returning, .awaitingHost), (.returning, .returning):
            abandonCarry(&actions)
        default: break
        }
    }

    private mutating func heard(_ message: FileDragMessage, _ stream: UInt32, _ actions: inout [FileDragAction]) {
        switch message {
        case .offer(let mode):
            if Self.isFromHost(stream) {
                offered(mode, stream, &actions)
            } else if mode == .carry, let carry, carry.stream == nil {
                self.carry?.stream = stream
            }
        case .taken:
            guard carry?.stream == stream, carry?.step == .awaitingHost else { return }
            carry?.step = .returning
            actions += [.watchPointer(true), .pushToMac, .start(.returning)]
        case .back:
            guard !Self.isFromHost(stream), carry?.stream == stream, carry?.step == .crossing || carry?.step == .carried
            else { return }
            let held = handOnHost
            endCarry(&actions)
            guard held, canCarry else { return }
            actions += [.postRelease, .watchPointer(true), .pushToMac, .start(.returning)]
            carry = Carry(stream: stream, step: .returning)
        case .result:
            // Results of the Host's transfers are this Mac's to give.
            if !Self.isFromHost(stream), carry?.stream == stream { endCarry(&actions) }
        case .stop:
            dragged[stream] = nil
            if carry?.stream == stream { endCarry(&actions) }
        }
    }

    private mutating func offered(_ mode: FileOfferMode, _ stream: UInt32, _ actions: inout [FileDragAction]) {
        guard connected, carry?.stream != stream, dragged[stream] == nil else { return }
        actions.append(.receive(stream: stream))
        // Section 10: only the hand on the Host brings its files onto this Mac's pointer.
        if mode == .carry, handOnHost, canCarry, carry == nil {
            actions += [.postRelease, .start(.returning)]
            carry = Carry(stream: stream, step: .awaitingHost)
        } else {
            actions += [.moveToDrop(stream: stream), .tellResult(stream: stream, .inDrop)]
        }
    }

    private mutating func dragEnded(
        _ stream: UInt32, taken: Bool, askedForFiles: Bool, justBegun: Bool, _ actions: inout [FileDragAction]
    ) {
        if drag?.own == stream { dragOver(&actions) }
        if let ended = dragged.removeValue(forKey: stream) {
            if taken, askedForFiles || ended.whole {
                actions += [.tellResult(stream: stream, .dropped), .keep(stream: stream)]
            } else if taken {
                // A program took it without the addresses of what had not arrived.
                actions += [.moveToDrop(stream: stream), .tellResult(stream: stream, .inDrop), .keep(stream: stream)]
            } else if ended.released, !ended.whole || justBegun {
                // Let go at the edge. Or a program that reads only addresses got none for a file still arriving and
                // refused the drop, which cannot be told apart from nobody taking it.
                actions += [.moveToDrop(stream: stream), .tellResult(stream: stream, .inDrop)]
            } else {
                actions += [.tellResult(stream: stream, .cancelled), .discard(stream: stream)]
            }
        } else if carry?.stream == stream, carry?.step == .starting {
            // It never began.
            abandonCarry(&actions)
        }
    }

    /// Gives the carry up where it stands. The Host's files go to `Drop`, so that they are never nowhere; this Mac's
    /// files are where they were, or with the Host, which answers for them.
    private mutating func abandonCarry(_ actions: inout [FileDragAction]) {
        let abandoned = carry
        endCarry(&actions)
        guard let abandoned, let stream = abandoned.stream, Self.isFromHost(stream) else { return }
        actions += [.moveToDrop(stream: stream), .tellResult(stream: stream, .inDrop)]
    }

    /// Stops what the carry has running.
    private mutating func endCarry(_ actions: inout [FileDragAction]) {
        switch carry?.step {
        case .crossing: actions.append(.cancel(.crossing))
        case .carried: actions.append(.watchPointer(false))
        case .awaitingHost: actions.append(.cancel(.returning))
        case .returning: actions += [.stopPushing, .watchPointer(false), .cancel(.returning)]
        case .starting, nil: break
        }
        carry = nil
    }

    private mutating func tellHandDown(_ actions: inout [FileDragAction]) {
        toldDown = true
        actions.append(.tellHand(down: true))
    }

    private mutating func tellHandUp(_ actions: inout [FileDragAction]) {
        guard toldDown else { return }
        toldDown = false
        actions.append(.tellHand(down: false))
    }

    private mutating func showEdge(_ actions: inout [FileDragAction]) {
        guard !edgeShown else { return }
        edgeShown = true
        actions.append(.showEdge)
    }

    private mutating func hideEdge(_ actions: inout [FileDragAction]) {
        guard edgeShown else { return }
        edgeShown = false
        actions.append(.hideEdge)
    }
}
