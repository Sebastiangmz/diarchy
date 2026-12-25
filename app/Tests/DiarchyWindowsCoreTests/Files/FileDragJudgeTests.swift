import DiarchyWindowsCore
import Testing

/// A judge and the drags of one story. Streams: odd ones are the Mac's, even ones the Host's.
private struct Story {
    var judge = FileDragJudge()

    init(kvm: Bool = true, canControl: Bool = true, connected: Bool = true) {
        _ = judge.answer(.conditions(kvm: kvm, canControl: canControl, connected: connected))
    }

    mutating func says(_ event: FileDragEvent) -> [FileDragAction] { judge.answer(event) }

    /// The user's drag reaches the edge, is let go there by Diarchy and carried to the Host as stream 1.
    mutating func carryToHost() -> [FileDragAction] {
        _ = says(.handDown(onHost: false))
        _ = says(.macDrag(began: true, own: nil))
        _ = says(.atEdge(true))
        let actions = says(.droppedAtEdge)
        _ = says(.message(.offer(.carry), stream: 1))
        return actions
    }

    /// The hand drags on the Host, the Host offers stream 2 and the pointer comes back.
    mutating func carryFromHost() -> [FileDragAction] {
        _ = says(.handDown(onHost: true))
        var actions = says(.message(.offer(.carry), stream: 2))
        actions += says(.message(.taken, stream: 2))
        actions += says(.pointerOnMac)
        return actions
    }

    /// The same, with the drag running on the Mac. `whole`: all files had arrived when it began.
    mutating func dragFromHost(whole: Bool = false) {
        _ = carryFromHost()
        if whole { _ = says(.arrivalComplete(stream: 2)) }
        _ = says(.macDrag(began: true, own: 2))
    }
}

// MARK: 6.2, Mac to Host

struct MacToHostTests {
    @Test func draggedFilesShowTheEdgeUntilTheDragIsOver() {
        var story = Story()
        #expect(story.says(.macDrag(began: true, own: nil)) == [.showEdge])
        #expect(story.says(.macDrag(began: false, own: nil)) == [.hideEdge])
    }

    @Test func noEdgeWithoutAHost() {
        var story = Story(connected: false)
        #expect(story.says(.macDrag(began: true, own: nil)) == [])
        #expect(story.says(.conditions(kvm: true, canControl: true, connected: true)).contains(.showEdge))
    }

    @Test func theEdgeEndsTheDragAndCarriesTheFilesOver() {
        var story = Story()
        _ = story.says(.macDrag(began: true, own: nil))
        #expect(story.says(.atEdge(true)) == [.postRelease])
        #expect(
            story.says(.droppedAtEdge) == [
                .hideEdge, .tellHand(down: true), .offer(.carry), .crossToHost, .start(.crossing),
            ])
    }

    @Test(arguments: [(false, true), (true, false)])
    func withoutKVMOrPermissionTheEdgeWaitsForTheHand(kvm: Bool, canControl: Bool) {
        var story = Story(kvm: kvm, canControl: canControl)
        _ = story.says(.macDrag(began: true, own: nil))
        #expect(story.says(.atEdge(true)) == [])
        _ = story.says(.handUp)
        #expect(story.says(.droppedAtEdge) == [.hideEdge, .offer(.folder)])
    }

    @Test func lettingGoBeforeTheDropAtTheEdgeLeavesTheFilesThere() {
        var story = Story()
        _ = story.says(.macDrag(began: true, own: nil))
        _ = story.says(.atEdge(true))
        _ = story.says(.handUp)
        #expect(story.says(.droppedAtEdge) == [.hideEdge, .offer(.folder)])
    }

    @Test func aDropThatArrivesAfterTheReleaseIsStillTaken() {
        var story = Story()
        _ = story.says(.macDrag(began: true, own: nil))
        _ = story.says(.atEdge(true))
        _ = story.says(.handUp)
        _ = story.says(.macDrag(began: false, own: nil))
        #expect(story.says(.droppedAtEdge) == [.offer(.folder)])
    }

    @Test func theHandLettingGoOnTheHostIsToldAndEndsTheWatch() {
        var story = Story()
        _ = story.carryToHost()
        #expect(story.says(.handUp) == [.tellHand(down: false), .cancel(.crossing)])
        #expect(story.says(.pointerOnMac) == [])
        #expect(story.says(.message(.result(.dropped), stream: 1)) == [])
    }

    @Test func aPointerThatStillMovesHereAfterTheCrossingPutsTheFilesIntoDrop() {
        var story = Story()
        _ = story.carryToHost()
        #expect(story.says(.timer(.crossing)) == [.watchPointer(true)])
        #expect(
            story.says(.pointerOnMac) == [
                .tellStop(stream: 1), .watchPointer(false), .tellHand(down: false), .offerAgainToFolder(stream: 1),
            ])
        #expect(story.says(.pointerOnMac) == [])
    }

    /// The button is still down after the posted release, and a program can begin its drag once more with it.
    @Test func aSecondDragWithTheSameHandIsNotTaken() {
        var story = Story()
        _ = story.carryToHost()
        #expect(story.says(.macDrag(began: true, own: nil)) == [])
        #expect(story.says(.atEdge(true)) == [])
        _ = story.says(.handUp)
        #expect(story.says(.macDrag(began: true, own: nil)) == [.showEdge])
    }

    @Test func theHostsAnswerEndsTheWatch() {
        var story = Story()
        _ = story.carryToHost()
        _ = story.says(.timer(.crossing))
        #expect(story.says(.message(.result(.failed), stream: 1)) == [.watchPointer(false)])
        #expect(story.says(.pointerOnMac) == [])
    }
}

// MARK: 6.3, Host to Mac

struct HostToMacTests {
    @Test func aPressAndReleaseOnTheHostAreToldToIt() {
        var story = Story()
        #expect(story.says(.handDown(onHost: true)) == [.tellHand(down: true)])
        #expect(story.says(.handUp) == [.tellHand(down: false)])
        #expect(story.says(.handDown(onHost: false)) == [])
    }

    @Test func aCarriedOfferIsTakenWithARelease() {
        var story = Story()
        _ = story.says(.handDown(onHost: true))
        #expect(
            story.says(.message(.offer(.carry), stream: 2)) == [.receive(stream: 2), .postRelease, .start(.returning)])
    }

    @Test func oncefreeTheEdgeIsPushedUntilThePointerIsBack() {
        var story = Story()
        _ = story.says(.handDown(onHost: true))
        _ = story.says(.message(.offer(.carry), stream: 2))
        #expect(story.says(.message(.taken, stream: 2)) == [.watchPointer(true), .pushToMac, .start(.returning)])
        #expect(
            story.says(.pointerOnMac) == [
                .stopPushing, .watchPointer(false), .cancel(.returning), .startDrag(stream: 2, originals: false),
            ])
    }

    @Test func aPointerThatDoesNotComeBackPutsTheFilesIntoDrop() {
        var story = Story()
        _ = story.says(.handDown(onHost: true))
        _ = story.says(.message(.offer(.carry), stream: 2))
        _ = story.says(.message(.taken, stream: 2))
        #expect(
            story.says(.timer(.returning)) == [
                .stopPushing, .watchPointer(false), .cancel(.returning), .moveToDrop(stream: 2),
                .tellResult(stream: 2, .inDrop),
            ])
        #expect(story.says(.pointerOnMac) == [])
    }

    @Test func aHostThatNeverEndsItsDragPutsTheFilesIntoDrop() {
        var story = Story()
        _ = story.says(.handDown(onHost: true))
        _ = story.says(.message(.offer(.carry), stream: 2))
        #expect(
            story.says(.timer(.returning)) == [
                .cancel(.returning), .moveToDrop(stream: 2), .tellResult(stream: 2, .inDrop),
            ])
    }

    @Test(arguments: [(asked: true, whole: false), (asked: false, whole: true)])
    func aTargetThatGetsTheFilesKeepsThem(asked: Bool, whole: Bool) {
        var story = Story()
        story.dragFromHost(whole: whole)
        #expect(
            story.says(.dragEnded(stream: 2, taken: true, askedForFiles: asked)) == [
                .hideEdge, .tellResult(stream: 2, .dropped), .keep(stream: 2),
            ])
    }

    /// The drag carries no address of what had not arrived when it began, whatever arrives while it runs.
    @Test(arguments: [false, true])
    func aDropWithoutThePromiseBeforeTheFilesArrivedPutsThemIntoDrop(arrivedMeanwhile: Bool) {
        var story = Story()
        story.dragFromHost()
        if arrivedMeanwhile { _ = story.says(.arrivalComplete(stream: 2)) }
        #expect(
            story.says(.dragEnded(stream: 2, taken: true, askedForFiles: false)) == [
                .hideEdge, .moveToDrop(stream: 2), .tellResult(stream: 2, .inDrop), .keep(stream: 2),
            ])
    }

    /// A browser refuses a drop without an address, which looks as if nobody had taken it.
    @Test(arguments: [false, true])
    func lettingGoOfFilesStillArrivingWhereNothingTakesThemPutsThemIntoDrop(arrivedMeanwhile: Bool) {
        var story = Story()
        story.dragFromHost()
        if arrivedMeanwhile { _ = story.says(.arrivalComplete(stream: 2)) }
        _ = story.says(.handUp)
        #expect(
            story.says(.dragEnded(stream: 2, taken: false, askedForFiles: false)) == [
                .hideEdge, .moveToDrop(stream: 2), .tellResult(stream: 2, .inDrop),
            ])
    }

    /// Escape ends the drag while the button is held; so does letting go where nothing takes files that are all there.
    @Test(arguments: [(released: false, whole: false), (released: false, whole: true), (released: true, whole: true)])
    func filesThatNobodyTakesAreNotKept(released: Bool, whole: Bool) {
        var story = Story()
        story.dragFromHost(whole: whole)
        if released { _ = story.says(.handUp) }
        #expect(
            story.says(.dragEnded(stream: 2, taken: false, askedForFiles: false)) == [
                .hideEdge, .tellResult(stream: 2, .cancelled), .discard(stream: 2),
            ])
    }

    /// A hand that wants the files left at the edge lets go when they have crossed already. Escape still throws them away.
    @Test(arguments: [(released: true, whole: true), (released: true, whole: false), (released: false, whole: true)])
    func filesLetGoJustAfterTheyCrossedGoToDrop(released: Bool, whole: Bool) {
        var story = Story()
        story.dragFromHost(whole: whole)
        if released { _ = story.says(.handUp) }
        let end: [FileDragAction] =
            released
            ? [.moveToDrop(stream: 2), .tellResult(stream: 2, .inDrop)]
            : [.tellResult(stream: 2, .cancelled), .discard(stream: 2)]
        #expect(
            story.says(.dragEnded(stream: 2, taken: false, askedForFiles: false, justBegun: true)) == [.hideEdge] + end)
    }

    /// Before the pointer is back, and while the Mac's drag is being started.
    @Test(arguments: [0, 1, 2])
    func lettingGoBeforeTheDragBeganPutsTheFilesIntoDrop(step: Int) {
        var story = Story()
        _ = story.says(.handDown(onHost: true))
        _ = story.says(.message(.offer(.carry), stream: 2))
        if step >= 1 { _ = story.says(.message(.taken, stream: 2)) }
        if step >= 2 { _ = story.says(.pointerOnMac) }
        let actions = story.says(.handUp)
        #expect(actions.contains(.moveToDrop(stream: 2)) && actions.contains(.tellResult(stream: 2, .inDrop)))
        #expect(!story.says(.pointerOnMac).contains(.startDrag(stream: 2, originals: false)))
    }

    @Test func aDragThatDidNotStartPutsTheFilesIntoDrop() {
        var story = Story()
        _ = story.carryFromHost()
        #expect(
            story.says(.dragEnded(stream: 2, taken: false, askedForFiles: false)) == [
                .moveToDrop(stream: 2), .tellResult(stream: 2, .inDrop),
            ])
    }

    /// Section 10: a Host alone can only fill Drop.
    @Test func anOfferWithoutTheHandOnTheHostOnlyReachesDrop() {
        var story = Story()
        let actions = story.says(.message(.offer(.carry), stream: 2))
        #expect(actions == [.receive(stream: 2), .moveToDrop(stream: 2), .tellResult(stream: 2, .inDrop)])
    }

    @Test func filesLeftAtTheHostsEdgeGoToDrop() {
        var story = Story(kvm: false)
        #expect(
            story.says(.message(.offer(.folder), stream: 2)) == [
                .receive(stream: 2), .moveToDrop(stream: 2), .tellResult(stream: 2, .inDrop),
            ])
    }

    /// Section 9: without Accessibility a carried offer can only go to Drop.
    @Test func withoutPermissionACarriedOfferGoesToDrop() {
        var story = Story(canControl: false)
        _ = story.says(.handDown(onHost: true))
        #expect(!story.says(.message(.offer(.carry), stream: 2)).contains(.postRelease))
    }
}

// MARK: 6.4, back again

struct BackAgainTests {
    @Test func theHostsFilesAtTheMacsEdgeGoBack() {
        var story = Story()
        story.dragFromHost()
        #expect(story.says(.atEdge(true)) == [.postRelease])
        #expect(
            story.says(.droppedAtEdge) == [
                .hideEdge, .tellBack(stream: 2), .discard(stream: 2), .crossToHost,
            ])
        #expect(story.says(.dragEnded(stream: 2, taken: true, askedForFiles: false)) == [])
    }

    @Test func theHostsFilesLetGoAtTheMacsEdgeAreDropped() {
        var story = Story(kvm: true)
        story.dragFromHost()
        _ = story.says(.handUp)
        #expect(story.says(.atEdge(true)) == [])
        #expect(story.says(.droppedAtEdge) == [.hideEdge, .tellResult(stream: 2, .cancelled), .discard(stream: 2)])
    }

    @Test func theMacsFilesBackFromTheHostsEdgeAreDraggedAgain() {
        var story = Story()
        _ = story.carryToHost()
        #expect(
            story.says(.message(.back, stream: 1)) == [
                .cancel(.crossing), .postRelease, .watchPointer(true), .pushToMac, .start(.returning),
            ])
        #expect(story.says(.pointerOnMac).contains(.startDrag(stream: 1, originals: true)))
        _ = story.says(.macDrag(began: true, own: 1))
        // They behave as the files they are: the edge carries them again.
        #expect(story.says(.atEdge(true)) == [.postRelease])
        #expect(story.says(.droppedAtEdge).contains(.offer(.carry)))
    }

    /// A small file has arrived long before the hand lets go: the Host has not answered yet, and the drag comes back.
    @Test func aSmallFileThatArrivedLongAgoStillComesBack() {
        var story = Story()
        _ = story.carryToHost()
        #expect(story.says(.timer(.crossing)) == [.watchPointer(true)])
        #expect(
            story.says(.message(.back, stream: 1)) == [
                .watchPointer(false), .postRelease, .watchPointer(true), .pushToMac, .start(.returning),
            ])
        #expect(
            story.says(.pointerOnMac) == [
                .stopPushing, .watchPointer(false), .cancel(.returning), .startDrag(stream: 1, originals: true),
            ])
    }

    @Test func theMacsFilesThatDoNotComeBackStayWhereTheyAre() {
        var story = Story()
        _ = story.carryToHost()
        _ = story.says(.message(.back, stream: 1))
        #expect(story.says(.timer(.returning)) == [.stopPushing, .watchPointer(false), .cancel(.returning)])
    }

    @Test func withKVMOffNothingGoesBack() {
        var story = Story()
        story.dragFromHost()
        _ = story.says(.conditions(kvm: false, canControl: true, connected: true))
        #expect(story.says(.atEdge(true)) == [])
    }
}

// MARK: Section 9

struct DragFailureTests {
    @Test func aLostConnectionEndsEverything() {
        var story = Story()
        story.dragFromHost()
        let lost = story.says(.conditions(kvm: true, canControl: true, connected: false))
        #expect(lost == [.tellStop(stream: 2), .hideEdge])
        #expect(story.says(.dragEnded(stream: 2, taken: true, askedForFiles: true)) == [])
    }

    @Test func aLostConnectionStopsThePushing() {
        var story = Story()
        _ = story.says(.handDown(onHost: true))
        _ = story.says(.message(.offer(.carry), stream: 2))
        _ = story.says(.message(.taken, stream: 2))
        let lost = story.says(.conditions(kvm: true, canControl: true, connected: false))
        #expect(lost == [.tellStop(stream: 2), .stopPushing, .watchPointer(false), .cancel(.returning)])
    }

    @Test func kvmOffDuringACarryCancelsIt() {
        var story = Story()
        _ = story.carryToHost()
        #expect(
            story.says(.conditions(kvm: false, canControl: true, connected: true)) == [
                .tellSettings(carry: false), .tellStop(stream: 1), .cancel(.crossing), .tellHand(down: false),
            ])
        #expect(story.says(.timer(.crossing)) == [])
    }

    @Test func kvmOffBeforeTheHostsDragArrivedCancelsIt() {
        var story = Story()
        _ = story.carryFromHost()
        #expect(
            story.says(.conditions(kvm: false, canControl: true, connected: true)) == [
                .tellSettings(carry: false), .tellResult(stream: 2, .cancelled), .discard(stream: 2),
                .tellHand(down: false),
            ])
    }

    @Test func theHostStoppingATransferEndsItWithoutAnAnswer() {
        var story = Story()
        _ = story.says(.handDown(onHost: true))
        _ = story.says(.message(.offer(.carry), stream: 2))
        _ = story.says(.message(.taken, stream: 2))
        #expect(story.says(.message(.stop, stream: 2)) == [.stopPushing, .watchPointer(false), .cancel(.returning)])
        #expect(story.says(.pointerOnMac) == [])
    }

    @Test func theHostLearnsTheSettingsWhenTheyChange() {
        var story = Story(kvm: false)
        #expect(story.says(.conditions(kvm: true, canControl: true, connected: true)) == [.tellSettings(carry: true)])
        #expect(story.says(.conditions(kvm: true, canControl: false, connected: true)) == [.tellSettings(carry: false)])
    }
}

// MARK: Every event in every state

/// What the actions did to the world, as far as the rules below need it.
private struct World: Hashable {
    var judge = FileDragJudge()
    var pushing = false
    var watching = false
    var edge = false
    var timers: Set<FileDragTimer> = []
    /// Incoming transfers that were accepted and have no end yet.
    var open: Set<UInt32> = []
    var macDrag = false
    var macDragOwn: UInt32?
    /// The judge asked for a carried offer whose stream it does not know yet.
    var naming = false

    /// Applies `event` and whatever the actions say. Returns what went wrong.
    mutating func apply(_ event: FileDragEvent) -> [String] {
        var wrong: [String] = []
        switch event {
        case .macDrag(let began, let own): (macDrag, macDragOwn) = (began, own)
        case .droppedAtEdge: macDrag = false
        case .dragEnded(let stream, _, _, _): if stream == macDragOwn { macDrag = false }
        case .timer(let timer): timers.remove(timer)
        case .message(.stop, let stream): open.remove(stream)
        default: break
        }
        for action in judge.answer(event) {
            switch action {
            case .showEdge:
                if edge || !macDrag { wrong.append("edge shown without a drag") }
                edge = true
            case .hideEdge:
                if !edge { wrong.append("edge hidden twice") }
                edge = false
            case .pushToMac: pushing = true
            case .stopPushing:
                if !pushing { wrong.append("stopped a push that did not run") }
                pushing = false
            case .watchPointer(let on): watching = on
            case .start(let timer): timers.insert(timer)
            case .cancel(let timer): timers.remove(timer)
            case .offer(let mode): naming = mode == .carry
            case .receive(let stream): open.insert(stream)
            case .startDrag(let stream, let originals):
                if !originals && !open.contains(stream) { wrong.append("drag of a transfer that is over") }
            case .tellBack(let stream), .tellResult(let stream, _), .tellStop(let stream): open.remove(stream)
            case .moveToDrop(let stream), .keep(let stream), .discard(let stream):
                if stream % 2 != 0 { wrong.append("arrival action on a transfer of the Mac") }
            default: break
            }
        }
        if naming {
            naming = false
            wrong += apply(.message(.offer(.carry), stream: 1))
        }
        if pushing && !(watching && timers.contains(.returning)) { wrong.append("push without end") }
        if edge && !macDrag { wrong.append("edge left without a drag") }
        return wrong
    }

    /// Everything that was begun runs to its end, however it was left.
    mutating func settle() -> [String] {
        var wrong: [String] = []
        let ends: [FileDragEvent] = [
            .handUp, .timer(.crossing), .timer(.returning), .macDrag(began: false, own: nil),
            .dragEnded(stream: 2, taken: false, askedForFiles: false),
            .dragEnded(stream: 4, taken: false, askedForFiles: false),
            .message(.result(.cancelled), stream: 1),
        ]
        for event in ends { wrong += apply(event) }
        if pushing || watching || edge || !timers.isEmpty { wrong.append("left something running") }
        if !open.isEmpty { wrong.append("a transfer ended without a word: \(open)") }
        return wrong
    }
}

struct FileDragJudgeStateTests {
    private static let events: [FileDragEvent] = {
        var events: [FileDragEvent] = [
            .atEdge(true), .atEdge(false), .droppedAtEdge, .handDown(onHost: true), .handDown(onHost: false), .handUp,
            .pointerOnMac, .timer(.crossing), .timer(.returning), .macDrag(began: false, own: nil),
        ]
        for bits in 0..<8 {
            events.append(.conditions(kvm: bits & 1 != 0, canControl: bits & 2 != 0, connected: bits & 4 != 0))
        }
        for own in [nil, 1, 2] as [UInt32?] { events.append(.macDrag(began: true, own: own)) }
        for stream in [1, 2, 4] as [UInt32] {
            let messages: [FileDragMessage] = [
                .offer(.carry), .offer(.folder), .taken, .back, .result(.dropped), .result(.failed), .stop,
            ]
            for message in messages { events.append(.message(message, stream: stream)) }
        }
        for stream in [1, 2] as [UInt32] {
            events.append(.arrivalComplete(stream: stream))
            for (taken, asked) in [(false, false), (true, false), (true, true)] {
                events.append(.dragEnded(stream: stream, taken: taken, askedForFiles: asked))
            }
            events.append(.dragEnded(stream: stream, taken: false, askedForFiles: false, justBegun: true))
        }
        return events
    }()

    /// The pointer is never pushed, nor an edge shown, once the transfer is over, and no transfer ends without a word
    /// to the Host. A Host that offers a stream number again is left out: the protocol uses each once.
    @Test func everyEventInEveryReachableStateKeepsTheRules() {
        var seen: Set<World> = [World()]
        var queue = [World()]
        var next = 0
        var failures: [String: String] = [:]
        while next < queue.count, failures.isEmpty {
            let world = queue[next]
            next += 1
            for event in Self.events {
                if case .message(.offer, let stream) = event, world.open.contains(stream) { continue }
                var after = world
                var wrong = after.apply(event)
                if !seen.contains(after) {
                    seen.insert(after)
                    queue.append(after)
                    var settled = after
                    wrong += settled.settle()
                    var cut = after
                    wrong += cut.apply(.conditions(kvm: true, canControl: true, connected: false))
                    if cut.pushing || cut.watching || cut.edge || !cut.timers.isEmpty || !cut.open.isEmpty {
                        wrong.append("a lost connection left something")
                    }
                }
                for message in wrong where failures[message] == nil {
                    failures[message] = "\(event) after \(world.judge)"
                }
            }
        }
        #expect(failures.isEmpty, "\(failures)")
        #expect(seen.count > 100, "the walk goes somewhere")
    }
}
