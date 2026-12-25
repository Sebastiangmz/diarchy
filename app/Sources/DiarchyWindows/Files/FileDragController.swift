import AppKit
import ApplicationServices
import DiarchyCore
import DiarchyWindowsCore
import Observation

/// Files dragged between the two computers (section 6): joins the judge, the edge, the listeners, the channel and the
/// transfers. It runs while the link is on.
@MainActor @Observable
final class FileDragController {
    /// What Diarchy.app is told. It changes at once when a transfer begins or ends, and four times a second meanwhile.
    private(set) var status = FilesStatus(state: .off)

    /// Files of this Mac on their way to the Host.
    private struct Outgoing {
        var sending: any FileSending
        var name: String
        var items: Int
        /// The last `arrived` of the Host.
        var confirmed: UInt64?
        /// All of them are there.
        var finished = false
        /// The Host put them somewhere: nobody will ask for the originals again.
        var answered = false
        /// They came back over the edge: nothing more is sent.
        var returned = false
    }

    /// Files of the Host on their way to this Mac.
    private struct Arrival {
        var files: any FileArriving
        var complete = false
        /// The items whose addresses a program could read from the drag: those that had arrived when it began.
        var addressed: Set<Int> = []
        /// The judge said what becomes of them.
        var settled = false
        /// On their way to the `Drop` folder.
        var moving = false
        var watching: Task<Void, Never>?
    }

    /// A drag that a program took, while it may still ask for the files through the promise.
    private struct Ending {
        var stream: UInt32
        var wait: Task<Void, Never>
    }

    /// How long a program that takes a promise may need to ask for it after the drop.
    private static let promiseWait: Duration = .seconds(1)
    /// A drag that nobody took and that ended so soon after it began was let go at the edge.
    private static let atEdge: Duration = .seconds(1)
    /// Movements towards the Mac while the pointer is expected back.
    private static let pushEvery: TimeInterval = 0.01
    /// How far a drag of Diarchy's own gets from the edge before the edge takes it again: it begins on the edge.
    private static let away: CGFloat = 24

    @ObservationIgnored private let channel: any FileChannel
    @ObservationIgnored private let maker: any FileTransferMaker
    @ObservationIgnored private let notify: @MainActor (WindowsHelperNotice) -> Void
    @ObservationIgnored private let pointer = EdgePointer()
    @ObservationIgnored private let edge = EdgePanel()
    @ObservationIgnored private var watcher: MacDragWatcher?
    @ObservationIgnored private var listener: HandListener?

    @ObservationIgnored private var hostSide: KVMSide = .left
    @ObservationIgnored private var kvm = false
    @ObservationIgnored private var canControl = false
    @ObservationIgnored private var enabled = false
    @ObservationIgnored private var connected = false

    @ObservationIgnored private var judge = FileDragJudge()
    @ObservationIgnored private var events: [FileDragEvent] = []
    @ObservationIgnored private var answering = false
    @ObservationIgnored private var timers: [FileDragTimer: Task<Void, Never>] = [:]
    @ObservationIgnored private var pushing: Timer?
    @ObservationIgnored private var ticker: Timer?

    /// The judge wants the edge; it is shown once the drag may be taken there.
    @ObservationIgnored private var edgeWanted = false
    @ObservationIgnored private var edgeArmed = true
    /// What the last drop on the edge gave.
    @ObservationIgnored private var drop: EdgePanel.Drop?
    @ObservationIgnored private var arrivalDrag: ArrivalDrag?
    @ObservationIgnored private var arrivalDragBegan = ContinuousClock.now
    @ObservationIgnored private var ending: Ending?
    /// Transfers whose promise a program asked for.
    @ObservationIgnored private var asked: Set<UInt32> = []

    @ObservationIgnored private var offers: [UInt32: [FileEntry]] = [:]
    /// The transfers that the Host has offered in this connection.
    @ObservationIgnored private var offered: Set<UInt32> = []
    @ObservationIgnored private var outgoing: [UInt32: Outgoing] = [:]
    @ObservationIgnored private var arrivals: [UInt32: Arrival] = [:]
    /// The last sending that the judge stopped, for the same files to go again.
    @ObservationIgnored private var stopped: Outgoing?

    init(
        channel: any FileChannel, maker: any FileTransferMaker,
        notify: @escaping @MainActor (WindowsHelperNotice) -> Void
    ) {
        self.channel = channel
        self.maker = maker
        self.notify = notify
        edge.onEnter = { [weak self] in self?.feed(.atEdge(true)) }
        edge.onExit = { [weak self] in self?.feed(.atEdge(false)) }
        edge.onDrop = { [weak self] drop in self?.droppedAtEdge(drop) }
        channel.onState = { [weak self] _ in self?.conditionsChanged() }
        channel.onMessage = { [weak self] message, stream in self?.received(message, on: stream) }
    }

    /// `enabled`: the link is on.
    func apply(hostSide: KVMSide, kvm: Bool, enabled: Bool) {
        self.hostSide = hostSide
        self.kvm = kvm
        guard enabled else { return shutdown() }
        if !self.enabled {
            self.enabled = true
            canControl = Self.mayControl()
            watcher = MacDragWatcher(
                onBegan: { [weak self] in self?.macDragBegan() },
                onEnded: { [weak self] in self?.feed(.macDrag(began: false, own: nil)) })
            watcher?.start()
            listen()
            channel.start()
        }
        conditionsChanged()
        screensChanged()
    }

    func shutdown() {
        guard enabled else { return }
        enabled = false
        channel.stop()
        conditionsChanged()
        watcher?.stop()
        watcher = nil
        listener?.stop()
        listener = nil
        arrivalDrag?.cancel()
        arrivalDrag = nil
        publish()
    }

    /// The permission can change in System Settings at any time, without an event.
    func readPermissions() {
        guard enabled else { return }
        let may = Self.mayControl()
        guard may != canControl || may && listener == nil else { return }
        canControl = may
        listen()
        conditionsChanged()
    }

    func screensChanged() {
        if edgeWanted, edgeArmed { edge.show(side: hostSide) }
    }

    func stopTransfer(_ stream: UInt32) {
        if let transfer = outgoing.removeValue(forKey: stream) {
            transfer.sending.stop()
        } else if let arrival = arrivals.removeValue(forKey: stream) {
            arrival.watching?.cancel()
            arrival.files.discard()
        } else {
            return
        }
        channel.send(.stop(reason: "Stopped on the Mac."), on: stream)
        if arrivalDrag?.stream == stream { arrivalDrag?.cancel() }
        feed(.message(.stop, stream: stream))
    }

    static func mayControl() -> Bool {
        // Since 27.3 a program can be trusted for chosen applications only, and then macOS drops what it posts.
        AXIsProcessTrusted() && CGPreflightPostEventAccess()
    }

    /// Diarchy.app offers to install on the Host when the message starts with these words.
    private static func worded(_ reason: String) -> String {
        let cure = "Update Diarchy on the host"
        guard !reason.hasPrefix(cure), let cured = reason.range(of: " \(cure).") else { return reason }
        return "\(cure). \(reason[..<cured.lowerBound])"
    }

    /// Only with the permission: macOS answers a program that listens without it with a lasting refusal, which then
    /// also counts after the user has granted the permission.
    private func listen() {
        listener?.stop()
        listener = nil
        guard canControl else { return }
        listener = HandListener(
            onDown: { [weak self] onHost in self?.feed(.handDown(onHost: onHost)) },
            onUp: { [weak self] in self?.handUp() },
            onMovement: { [weak self] in self?.feed(.pointerOnMac) })
    }

    private func conditionsChanged() {
        let ready = enabled && channel.state == .ready
        // Transfers do not survive the connection.
        if connected, !ready { connectionLost() }
        connected = ready
        feed(.conditions(kvm: kvm, canControl: canControl, connected: ready))
    }

    private func connectionLost() {
        let problem = FileProblem("The connection to the host was lost.")
        var lost = false
        for transfer in outgoing.values {
            transfer.sending.stop()
            lost = lost || !transfer.finished && !transfer.returned
        }
        for arrival in arrivals.values {
            arrival.watching?.cancel()
            arrival.files.fail(problem)
            lost = lost || !arrival.complete
        }
        outgoing = [:]
        arrivals = [:]
        offers = [:]
        offered = []
        stopped = nil
        if lost, enabled { say("Files were not transferred", "\(problem.message) Drag them again.") }
    }

    // MARK: The judge

    /// One event at a time, with all its actions, also when an action brings the next one.
    private func feed(_ event: FileDragEvent) {
        events.append(event)
        guard !answering else { return }
        answering = true
        while !events.isEmpty {
            for action in judge.answer(events.removeFirst()) {
                guard perform(action) else { break }
            }
        }
        answering = false
        publish()
    }

    /// `false` when what the other actions need did not come about.
    private func perform(_ action: FileDragAction) -> Bool {
        switch action {
        case .tellSettings(let carry):
            channel.send(.settings(hostEdge: hostSide.opposite, carry: carry), on: 0)
        case .tellHand(let down):
            channel.send(.hand(down: down), on: 0)
        case .showEdge:
            edgeWanted = true
            screensChanged()
        case .hideEdge:
            edgeWanted = false
            edge.hide()
        case .postRelease:
            listener?.holdDrags()
            pointer.release()
        case .crossToHost:
            pointer.crossToHost(side: hostSide)
        case .pushToMac:
            push()
        case .stopPushing:
            pushing?.invalidate()
            pushing = nil
        case .watchPointer(let on):
            // From now on a movement here says that Lan Mouse did not take the pointer, so nothing is held back.
            if on { listener?.letDrags() }
            listener?.watchPointer(on)
        case .start(let timer):
            start(timer)
        case .cancel(let timer):
            timers.removeValue(forKey: timer)?.cancel()
        case .offer(let mode):
            return offer(mode)
        case .offerAgainToFolder:
            listener?.letDrags()
            if let stopped { _ = send(stopped.sending.originals, mode: .folder) }
        case .receive(let stream):
            return receive(stream)
        case .startDrag(let stream, let originals):
            startDrag(stream, originals: originals)
        case .tellBack(let stream):
            channel.send(.back, on: stream)
        case .tellResult(let stream, let result):
            channel.send(.result(result, reason: ""), on: stream)
        case .tellStop(let stream):
            tellStop(stream)
        case .moveToDrop(let stream):
            moveToDrop(stream)
        case .keep(let stream):
            arrivals[stream]?.files.keep()
            settled(stream)
        case .discard(let stream):
            if arrivalDrag?.stream == stream { arrivalDrag?.cancel() }
            let arrival = arrivals.removeValue(forKey: stream)
            arrival?.watching?.cancel()
            arrival?.files.discard()
        }
        return true
    }

    private func start(_ timer: FileDragTimer) {
        let wait: Duration =
            switch timer {
            case .crossing: .milliseconds(500)
            case .returning: .seconds(1)
            }
        timers[timer]?.cancel()
        timers[timer] = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            self?.feed(.timer(timer))
        }
    }

    private func push() {
        pushing?.invalidate()
        pointer.pushToMac(side: hostSide)
        let timer = Timer(timeInterval: Self.pushEvery, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pointer.pushToMac(side: self.hostSide)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pushing = timer
    }

    // MARK: The edge and the Mac's drags

    private func macDragBegan() {
        endNow()
        edgeArmed = true
        feed(.macDrag(began: true, own: nil))
    }

    private func droppedAtEdge(_ drop: EdgePanel.Drop) {
        self.drop = drop
        feed(.droppedAtEdge)
        self.drop = nil
    }

    private func handUp() {
        // A drag that has not begun yet must not begin without the hand.
        arrivalDrag?.cancel()
        feed(.handUp)
    }

    private func startDrag(_ stream: UInt32, originals: Bool) {
        let items: [ArrivalDrag.Item]
        if originals {
            items = (outgoing[stream]?.sending.originals ?? []).map { url in
                ArrivalDrag.Item(
                    name: url.lastPathComponent, isFolder: url.hasDirectoryPath, url: url, arrives: nil)
            }
        } else if let files = arrivals[stream]?.files {
            items = zip(files.items, files.addresses).enumerated().map { index, item in
                ArrivalDrag.Item(name: item.0.name, isFolder: item.0.isFolder, url: item.1) {
                    try await files.complete(item: index)
                }
            }
        } else {
            items = []
        }
        guard !items.isEmpty else {
            return feed(.dragEnded(stream: stream, taken: false, askedForFiles: false))
        }
        // The drag that starts follows the hand's movements.
        listener?.letDrags()
        let drag = ArrivalDrag(stream: stream, items: items, pointer: pointer)
        drag.onPrepare = { [weak self] in
            self?.edgeArmed = false
            guard let files = self?.arrivals[stream]?.files else { return }
            self?.arrivals[stream]?.addressed = Set(files.items.indices.filter { files.isComplete(item: $0) })
        }
        drag.onBegan = { [weak self] in
            guard let self else { return }
            endNow()
            arrivalDragBegan = .now
            if lacksAddresses(stream) == false { feed(.arrivalComplete(stream: stream)) }
            feed(.macDrag(began: true, own: stream))
        }
        drag.onMoved = { [weak self] point in self?.arrivalDragMoved(to: point) }
        drag.onAsked = { [weak self] in
            guard let self else { return }
            asked.insert(stream)
            if ending?.stream == stream { endNow() }
        }
        drag.onEnded = { [weak self] taken in self?.arrivalDragEnded(stream, taken: taken) }
        drag.onFailed = { [weak self] in
            self?.feed(.dragEnded(stream: stream, taken: false, askedForFiles: false))
        }
        arrivalDrag = drag
        drag.start()
    }

    private func arrivalDragMoved(to point: NSPoint) {
        guard !edgeArmed, let frame = EdgePanel.frame(hostSide),
            !frame.insetBy(dx: -Self.away, dy: -Self.away).contains(point)
        else { return }
        edgeArmed = true
        arrivalDrag?.uncover()
        screensChanged()
    }

    /// Some of the Host's files had no address in their drag.
    private func lacksAddresses(_ stream: UInt32) -> Bool? {
        arrivals[stream].map { $0.addressed.count < $0.files.items.count }
    }

    private func arrivalDragEnded(_ stream: UInt32, taken: Bool) {
        arrivalDrag = nil
        // Nobody took it: the listener's word of the release may still be on its way, while Escape leaves the button
        // down. A drop that was taken can be Diarchy's own release, after which macOS reads the button as up too.
        if !taken, !CGEventSource.buttonState(.hidSystemState, button: .left) { feed(.handUp) }
        feed(.macDrag(began: false, own: stream))
        let early = taken && !asked.contains(stream) && lacksAddresses(stream) == true
        guard early else { return finishDrag(stream, taken: taken) }
        // A program that takes the promise asks for it soon; one that took the address has nothing to ask.
        ending = Ending(
            stream: stream,
            wait: Task { [weak self] in
                try? await Task.sleep(for: Self.promiseWait)
                guard !Task.isCancelled else { return }
                self?.endNow()
            })
    }

    private func endNow() {
        guard let ending else { return }
        self.ending = nil
        ending.wait.cancel()
        finishDrag(ending.stream, taken: true)
    }

    private func finishDrag(_ stream: UInt32, taken: Bool) {
        let askedForFiles = asked.remove(stream) != nil
        // Nobody read an address.
        if !taken { arrivals[stream]?.addressed = [] }
        let justBegun = ContinuousClock.now - arrivalDragBegan < Self.atEdge
        feed(.dragEnded(stream: stream, taken: taken, askedForFiles: askedForFiles, justBegun: justBegun))
        if outgoing[stream]?.returned == true { outgoing[stream] = nil }
    }

    // MARK: Transfers

    private func offer(_ mode: FileOfferMode) -> Bool {
        guard let drop else { return false }
        guard let stream = send(drop.urls, mode: mode) else { return false }
        if mode == .carry {
            channel.sender(.picture(drop.picture), stream)
            feed(.message(.offer(mode), stream: stream))
        }
        return true
    }

    private func send(_ urls: [URL], mode: FileOfferMode) -> UInt32? {
        let title = "Files were not sent to the host"
        guard connected, let first = urls.first else {
            say(title, "The host is not connected.")
            return nil
        }
        let stream = channel.newStream()
        let line = channel.sender
        do throws(FileProblem) {
            let sending = try maker.send(urls, mode: mode, on: stream) { [weak self] message, stream in
                line(message, stream)
                // A sending that cannot go on says so only to the Host.
                guard case .stop(let reason) = message else { return }
                Task { @MainActor [weak self] in self?.sendingGaveUp(stream, reason) }
            }
            outgoing[stream] = Outgoing(sending: sending, name: first.lastPathComponent, items: urls.count)
            return stream
        } catch {
            say(title, error.message)
            return nil
        }
    }

    private func sendingGaveUp(_ stream: UInt32, _ reason: String) {
        guard let transfer = outgoing.removeValue(forKey: stream) else { return }
        transfer.sending.stop()
        say("Files were not sent to the host", reason)
        feed(.message(.stop, stream: stream))
    }

    private func tellStop(_ stream: UInt32) {
        channel.send(.stop(reason: "The drag did not get across."), on: stream)
        if let transfer = outgoing.removeValue(forKey: stream) {
            transfer.sending.stop()
            stopped = transfer
        }
        if arrivalDrag?.stream == stream { arrivalDrag?.cancel() }
        if let arrival = arrivals.removeValue(forKey: stream) {
            arrival.watching?.cancel()
            arrival.files.fail(FileProblem("The drag did not get across."))
        }
    }

    private func receive(_ stream: UInt32) -> Bool {
        guard let entries = offers.removeValue(forKey: stream) else { return false }
        do throws(FileProblem) {
            let files = try maker.receive(entries, on: stream, through: channel.sender)
            arrivals[stream] = Arrival(files: files)
            arrivals[stream]?.watching = Task { [weak self] in
                do {
                    for item in files.items.indices { try await files.complete(item: item) }
                } catch {
                    // Whoever ended the transfer told the user.
                    return
                }
                self?.completed(stream)
            }
            return true
        } catch {
            failed(stream, error)
            return false
        }
    }

    private func completed(_ stream: UInt32) {
        guard arrivals[stream]?.complete == false else { return }
        arrivals[stream]?.complete = true
        feed(.arrivalComplete(stream: stream))
        letGo(stream)
        publish()
    }

    /// The judge has said that they stay; the object stays while data still comes.
    private func settled(_ stream: UInt32) {
        arrivals[stream]?.settled = true
        letGo(stream)
    }

    /// Only now it is known what the user got, and what of it was left out.
    private func letGo(_ stream: UInt32) {
        guard let arrival = arrivals[stream], arrival.complete, arrival.settled, !arrival.moving else { return }
        arrivals[stream] = nil
        let leftOut = arrival.files.leftOut
        guard leftOut > 0 else { return }
        say(
            "Not everything was copied",
            "\(leftOut == 1 ? "1 item" : "\(leftOut) items") stayed on the host: links and special files are not copied.")
    }

    private func moveToDrop(_ stream: UInt32) {
        if arrivalDrag?.stream == stream { arrivalDrag?.cancel() }
        guard let arrival = arrivals[stream] else { return }
        let files = arrival.files
        // What a program may have taken by its address stays where it is.
        let items = files.items.indices.filter { !arrival.addressed.contains($0) }
        guard let first = items.first else { return settled(stream) }
        let name = summary(files.items[first].name, items.count)
        let one = items.count == 1
        arrivals[stream]?.moving = true
        Task { [weak self] in
            do {
                _ = try await files.moveToDrop(items: items)
                self?.say("Files from the host", "\(name) \(one ? "is" : "are") in Drop/from-host.")
                self?.arrivals[stream]?.moving = false
                self?.settled(stream)
            } catch {
                // A transfer that was stopped or has failed is gone already, and the user knows.
                guard let self, arrivals.removeValue(forKey: stream) != nil else { return }
                say("Files from the host did not arrive", (error as? FileProblem)?.message ?? error.localizedDescription)
            }
            self?.publish()
        }
    }

    private func failed(_ stream: UInt32, _ problem: FileProblem) {
        channel.send(.result(.failed, reason: problem.message), on: stream)
        let arrival = arrivals.removeValue(forKey: stream)
        arrival?.watching?.cancel()
        say("Files from the host did not arrive", problem.message)
        if arrivalDrag?.stream == stream { arrivalDrag?.cancel() }
        feed(.message(.stop, stream: stream))
    }

    private func received(_ message: FileMessage, on stream: UInt32) {
        switch message {
        case .offer(let mode, let entries):
            guard stream % 2 == 0 else { return }
            offered.insert(stream)
            offers[stream] = entries
            feed(.message(.offer(mode), stream: stream))
        case .entries, .listed, .data, .fileEnd:
            guard let files = arrivals[stream]?.files else { return }
            do throws(FileProblem) {
                try files.receive(message)
            } catch {
                failed(stream, error)
            }
        case .arrived(let bytes):
            guard let transfer = outgoing[stream] else { return }
            transfer.sending.arrived(bytes: bytes)
            outgoing[stream]?.confirmed = bytes
            if let total = transfer.sending.progress.total, bytes >= total { publish() }
        case .taken:
            feed(.message(.taken, stream: stream))
        case .back:
            guard let transfer = outgoing[stream] else { return }
            transfer.sending.stop()
            outgoing[stream]?.returned = true
            feed(.message(.back, stream: stream))
        case .result(let result, let reason):
            guard stream % 2 == 1 else { return }
            switch result {
            case .dropped, .inDrop:
                outgoing[stream]?.answered = true
            case .cancelled:
                outgoing.removeValue(forKey: stream)?.sending.stop()
            case .failed:
                // Said here too: a locked Host shows no notice.
                guard let transfer = outgoing.removeValue(forKey: stream) else { break }
                transfer.sending.stop()
                say("Files were not sent to the host", reason)
            }
            feed(.message(.result(result), stream: stream))
        case .stop(let reason):
            if let transfer = outgoing.removeValue(forKey: stream) {
                transfer.sending.stop()
            } else if let arrival = arrivals.removeValue(forKey: stream) {
                arrival.watching?.cancel()
                arrival.files.fail(FileProblem(reason))
                say("Files from the host did not arrive", reason)
                if arrivalDrag?.stream == stream { arrivalDrag?.cancel() }
            } else if stream % 2 == 0, !offered.contains(stream) {
                // The offer itself was refused: its list could not be read.
                say("Files from the host did not arrive", reason)
            }
            feed(.message(.stop, stream: stream))
        case .hello, .ping, .pong, .settings, .hand, .picture:
            break
        }
    }

    // MARK: Status and notices

    private func say(_ title: String, _ body: String) {
        notify(WindowsHelperNotice(title: title, body: body))
    }

    private func summary(_ name: String, _ count: Int) -> String {
        count == 1 ? name : "\(name) and \(count - 1) more"
    }

    private func publish() {
        var travelling: [FilesStatus.Transfer] = []
        for (stream, transfer) in outgoing where !transfer.returned {
            let progress = transfer.sending.progress
            // Only the Host can say that all is there: it sends a last `arrived` then, also for no bytes at all.
            if let total = progress.total, let confirmed = transfer.confirmed, confirmed >= total {
                outgoing[stream]?.finished = true
                if transfer.answered { outgoing[stream] = nil }
                continue
            }
            travelling.append(
                FilesStatus.Transfer(
                    id: stream, name: transfer.name, items: transfer.items, toHost: true, done: progress.done,
                    total: progress.total))
        }
        for (stream, arrival) in arrivals where !arrival.complete {
            let progress = arrival.files.progress
            travelling.append(
                FilesStatus.Transfer(
                    id: stream, name: arrival.files.items.first?.name ?? "", items: arrival.files.items.count,
                    toHost: false, done: progress.done, total: progress.total))
        }
        travelling.sort { $0.id < $1.id }

        let (state, message): (FilesStatus.State, String) =
            if !enabled {
                (.off, "")
            } else {
                switch channel.state {
                case .stopped, .connecting: (.connecting, "")
                case .ready: (.ready, "")
                case .unavailable(let reason): (.unavailable, Self.worded(reason))
                }
            }
        let next = FilesStatus(state: state, message: message, transfers: travelling)
        if next != status { status = next }
        tick(while: !travelling.isEmpty)
    }

    private func tick(while travelling: Bool) {
        guard travelling else {
            ticker?.invalidate()
            ticker = nil
            return
        }
        guard ticker == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.publish() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }
}

extension KVMSide {
    /// The side of the Host's screen where this Mac is.
    fileprivate var opposite: KVMSide {
        switch self {
        case .left: .right
        case .right: .left
        case .top: .bottom
        case .bottom: .top
        }
    }
}
