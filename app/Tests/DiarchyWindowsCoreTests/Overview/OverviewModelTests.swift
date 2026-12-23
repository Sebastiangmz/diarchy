import CoreGraphics
import DiarchyCore
import DiarchyWindowsCore
import Foundation
import Testing

/// The panel's pauses end when the test says so. It does not hold the scene, whose end leaves the model asleep.
@MainActor
private final class Clock {
    private var wakers: [AsyncStream<Void>.Continuation] = []

    func pause() async {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        wakers.append(continuation)
        for await _ in stream { return }
    }

    func elapse() {
        let waiting = wakers
        wakers = []
        waiting.forEach { $0.yield() }
    }
}

/// The panel with its fakes. The bounds give two columns for each computer when each has four windows.
@MainActor
private final class Scene {
    let session = FakeSession()
    let mac = FakeMac()
    let presenter = FakePresenter()
    let pointer = FakePointer()
    var dismissals = 0
    private let clock = Clock()

    lazy var model: OverviewModel = {
        let model = OverviewModel(
            session: session, mac: mac, presenter: presenter, pointer: pointer,
            sleep: { [clock] _ in await clock.pause() })
        model.hostSide = .right
        model.bounds = CGRect(x: 0, y: 0, width: 1000, height: 700)
        model.onDismiss = { [weak self, weak model] in
            self?.dismissals += 1
            model?.close()
        }
        return model
    }()

    func elapse() { clock.elapse() }

    func ids(_ computer: Computer) -> [OverviewCard.ID] { model.cards(on: computer).map(\.id) }

    func card(_ id: OverviewCard.ID) -> OverviewCard? {
        (model.cards(on: .mac) + model.cards(on: .host)).first { $0.id == id }
    }

    /// Lets the tasks that an action started run to their end.
    func settle() async { for _ in 0..<20 { await Task.yield() } }
}

@MainActor
struct OverviewModelTests {
    @Test func windowsAreListedWhereTheyAreShown() {
        let scene = Scene()
        scene.session.windows = [
            hostWindow("a"), hostWindow("b", taken: true), hostWindow("c"),
            // The viewer of a sent Mac window must not show up a second time.
            hostWindow("v", "Plan", app: "diarchy-mac-window"),
        ]
        scene.presenter.presented = ["b", "c"]
        scene.mac.windows = [macWindow(1), macWindow(2, "Plan", sent: true)]
        scene.model.open()

        #expect(scene.ids(.mac) == [.mac(1), .host("b"), .host("c")])
        #expect(scene.ids(.host) == [.host("a"), .mac(2)])
        let foreign = (scene.model.cards(on: .mac) + scene.model.cards(on: .host)).filter(\.isForeign).map(\.id)
        #expect(foreign == [.host("b"), .host("c"), .mac(2)])
    }

    @Test func namesAreThoseAPersonWouldUse() {
        let scene = Scene()
        scene.session.windows = [
            hostWindow("a", "", app: "org.gnome.Nautilus"),
            hostWindow("b", "Chat", app: "chrome-web.whatsapp.com__-Default"),
            hostWindow("c", "~", app: "foot"),
        ]
        scene.model.open()
        let cards = scene.model.cards(on: .host)
        #expect(cards.map(\.app) == ["Nautilus", "web.whatsapp.com", "Foot"])
        #expect(cards[0].title == "Nautilus")
    }

    @Test func typingFiltersByTitleAndApplication() {
        let scene = Scene()
        scene.session.windows = [hostWindow("a", "Configuración de red", app: "org.omarchy.settings"), hostWindow("b", "vim")]
        scene.mac.windows = [macWindow(1, "Notas de la reunión", app: "Notes"), macWindow(2, "Inbox", app: "Mail")]
        scene.model.open()

        scene.model.filter = "configuracion"
        #expect(scene.ids(.host) == [.host("a")])
        #expect(scene.ids(.mac) == [])
        #expect(scene.model.selection == .host("a"))

        scene.model.filter = "  notes REUNION "
        #expect(scene.ids(.mac) == [.mac(1)])

        scene.model.filter = "nothing like this"
        #expect(scene.model.selection == nil)
        scene.model.activateSelection()
        #expect(scene.mac.calls.isEmpty && scene.session.calls.isEmpty && scene.dismissals == 0)
    }

    @Test func returnGoesToTheFirstMatch() {
        let scene = Scene()
        scene.mac.windows = [macWindow(1, "Inbox"), macWindow(2, "Plan")]
        scene.model.open()
        scene.model.filter = "plan"
        scene.model.activateSelection()
        #expect(scene.mac.calls == ["activate 2"])
        #expect(scene.dismissals == 1)
    }

    @Test func cardsKeepTheirPlaceWhileThePanelIsOpen() {
        let scene = Scene()
        scene.session.windows = [("x", "3"), ("y", "1"), ("z", "3")].map { hostWindow($0.0, workspace: $0.1) }
        scene.mac.windows = [macWindow(1), macWindow(2)]
        scene.model.open()
        // By workspace on the Host, in front first on the Mac.
        #expect(scene.ids(.host) == [.host("y"), .host("x"), .host("z")])
        #expect(scene.ids(.mac) == [.mac(1), .mac(2)])

        scene.mac.windows = [macWindow(3), macWindow(2), macWindow(1)]
        scene.session.windows.reverse()
        #expect(scene.ids(.mac) == [.mac(1), .mac(2), .mac(3)])
        #expect(scene.ids(.host) == [.host("y"), .host("x"), .host("z")])

        scene.model.close()
        scene.model.open()
        #expect(scene.ids(.mac) == [.mac(3), .mac(2), .mac(1)])
    }

    // MARK: Click and Return

    @Test func clickOnAMacWindowActivatesItEvenWhenTheHostShowsIt() {
        let scene = Scene()
        scene.mac.windows = [macWindow(1), macWindow(2, sent: true)]
        scene.model.open()
        scene.model.activate(.mac(2))
        #expect(scene.mac.calls == ["activate 2"])
        #expect(scene.dismissals == 1)
    }

    @Test func clickOnAHostWindowThatTheMacShowsGoesToItsMacWindow() {
        let scene = Scene()
        scene.session.windows = [hostWindow("a", taken: true), hostWindow("b", taken: true)]
        scene.presenter.presented = ["a"]
        scene.model.open()
        scene.model.activate(.host("a"))
        #expect(scene.presenter.calls == ["focus a"])
        // Taken without a Mac window: it needs one.
        scene.model.open()
        scene.model.activate(.host("b"))
        #expect(scene.presenter.calls == ["focus a", "bringToMac b"])
    }

    @Test func withKVMAClickFocusesOnTheHostAndMovesThePointerOver() async {
        let scene = Scene()
        scene.session.windows = [hostWindow("a")]
        scene.model.kvm = true
        scene.model.hostSide = .left
        scene.model.open()
        scene.model.activate(.host("a"))
        await scene.settle()
        #expect(scene.session.calls.filter { $0.hasPrefix("jump") } == ["jump a"])
        #expect(scene.pointer.crossings == [.left])
        #expect(scene.dismissals == 1)
        #expect(scene.presenter.calls.isEmpty)
    }

    @Test func withoutKVMAClickBringsTheHostWindowToTheMac() {
        let scene = Scene()
        scene.session.windows = [hostWindow("a")]
        scene.model.open()
        scene.model.activate(.host("a"))
        #expect(scene.presenter.calls == ["bringToMac a"])
        #expect(scene.pointer.crossings.isEmpty)
        #expect(scene.dismissals == 1)
    }

    @Test func aFailedJumpStaysOnTheCardAndLeavesThePointer() async {
        let scene = Scene()
        scene.session.windows = [hostWindow("a")]
        scene.session.failure = HostRequestError(code: "not_found", message: "That window is gone.")
        scene.model.kvm = true
        scene.model.open()
        scene.model.activate(.host("a"))
        await scene.settle()
        #expect(scene.model.problem(with: .host("a")) == "That window is gone.")
        #expect(scene.pointer.crossings.isEmpty)
        #expect(scene.dismissals == 0)
    }

    @Test func withoutAccessibilityAJumpFocusesButKeepsThePanelAndSaysWhatToAllow() async {
        let scene = Scene()
        scene.session.windows = [hostWindow("a")]
        scene.mac.canControl = false
        scene.model.kvm = true
        scene.model.open()
        scene.model.activate(.host("a"))
        await scene.settle()
        #expect(scene.session.calls.filter { $0.hasPrefix("jump") } == ["jump a"])
        #expect(scene.pointer.crossings.isEmpty && scene.dismissals == 0)
        #expect(scene.model.problem(with: .host("a"))?.contains(ControlPermission.current.page) == true)
    }

    @Test func closingThePanelBeforeTheHostAnswersLeavesThePointer() async {
        let scene = Scene()
        scene.session.windows = [hostWindow("a")]
        scene.session.jumpGate = Gate()
        scene.model.kvm = true
        scene.model.open()
        scene.model.activate(.host("a"))
        await scene.session.jumpGate!.reached(1)
        scene.model.activate(.host("a"))
        scene.model.close()
        scene.session.jumpGate!.open()
        await scene.settle()
        #expect(scene.session.jumpGate!.calls == 1)
        #expect(scene.pointer.crossings.isEmpty)
    }

    // MARK: Passing

    @Test func theButtonPassesAWindowToTheOtherComputer() async {
        let scene = Scene()
        scene.session.windows = [hostWindow("a"), hostWindow("b", taken: true), hostWindow("c", taken: true)]
        scene.presenter.presented = ["b"]
        scene.mac.windows = [macWindow(1), macWindow(2, sent: true)]
        scene.model.open()
        for id in [OverviewCard.ID.host("a"), .host("b"), .host("c"), .mac(1), .mac(2)] { scene.model.pass(id) }
        await scene.settle()
        #expect(scene.presenter.calls == ["bringToMac a", "giveBack b"])
        #expect(scene.session.calls.filter { $0.hasPrefix("give") } == ["give c"])
        #expect(scene.mac.calls == ["stopSending 2", "send 1"])
        #expect(scene.dismissals == 0)
    }

    @Test(arguments: [
        (HostSessionState.locked, "The host is locked. Unlock it first."),
        (.suspended, "Streaming is on. Switch it off to pass windows."),
        (.connecting, "Still connecting to the host. Try again in a moment."),
        (.unavailable("Update Diarchy on the host."), "Update Diarchy on the host."),
    ])
    func nothingIsPassedWhileTheHostCannotTakeIt(state: HostSessionState, reason: String) async {
        let scene = Scene()
        scene.session.state = state
        scene.session.windows = [hostWindow("a")]
        scene.mac.windows = [macWindow(1), macWindow(2, sent: true)]
        scene.model.kvm = true
        scene.model.open()

        scene.model.pass(.host("a"))
        scene.model.pass(.mac(1))
        await scene.settle()
        #expect(scene.presenter.calls.isEmpty && scene.mac.calls.isEmpty)
        #expect(scene.model.problem(with: .host("a")) == reason)
        #expect(scene.model.problem(with: .mac(1)) == reason)

        scene.model.activate(.host("a"))
        await scene.settle()
        #expect(scene.session.calls.allSatisfy { $0.hasPrefix("icon") })
        #expect(scene.pointer.crossings.isEmpty && scene.dismissals == 0)

        // Taking a Mac window back from the Host needs nothing from the Host.
        scene.model.pass(.mac(2))
        #expect(scene.mac.calls == ["stopSending 2"])
    }

    @Test func aWindowOnItsWayIsNotSentTwiceAndShowsWhyItFailed() async {
        let scene = Scene()
        scene.mac.windows = [macWindow(1)]
        scene.mac.sendGate = Gate()
        scene.mac.failure = HostRequestError(code: "usage", message: "8 windows are on the host. Close one there first.")
        scene.model.open()
        scene.model.pass(.mac(1))
        await scene.mac.sendGate!.reached(1)
        #expect(scene.model.progress(of: .mac(1)) == "Sending…")
        scene.model.pass(.mac(1))
        scene.mac.sendGate!.open()
        await scene.settle()
        #expect(scene.mac.calls == ["send 1"])
        #expect(scene.model.progress(of: .mac(1)) == nil)
        #expect(scene.model.problem(with: .mac(1)) == "8 windows are on the host. Close one there first.")

        scene.model.close()
        scene.model.open()
        #expect(scene.model.problem(with: .mac(1)) == nil)
    }

    @Test func aDropPassesOnlyOnTheOtherComputer() async {
        let scene = Scene()
        scene.session.windows = [hostWindow("a")]
        scene.mac.windows = [macWindow(1)]
        scene.model.open()
        scene.model.drop(.host("a"), on: .host)
        scene.model.drop(.mac(1), on: .mac)
        scene.model.drop(.mac(1), on: nil)
        await scene.settle()
        #expect(scene.presenter.calls.isEmpty && scene.mac.calls.isEmpty)
        scene.model.drop(.host("a"), on: .mac)
        scene.model.drop(.mac(1), on: .host)
        await scene.settle()
        #expect(scene.presenter.calls == ["bringToMac a"])
        #expect(scene.mac.calls == ["send 1"])
    }

    @Test func theAreaUnderThePointerIsTheDropTarget() {
        let scene = Scene()
        scene.model.open()
        #expect(scene.model.computer(at: CGPoint(x: 100, y: 300)) == .mac)
        #expect(scene.model.computer(at: CGPoint(x: 900, y: 300)) == .host)
        #expect(scene.model.computer(at: CGPoint(x: 900, y: -20)) == nil)
        scene.model.hostSide = .top
        #expect(scene.model.computer(at: CGPoint(x: 500, y: 60)) == .host)
        #expect(scene.model.computer(at: CGPoint(x: 500, y: 640)) == .mac)
    }

    // MARK: Arrow keys

    private func fourEach() -> Scene {
        let scene = Scene()
        scene.mac.windows = (1...4).map { macWindow($0) }
        scene.session.windows = ["a", "b", "c", "d"].map { hostWindow($0) }
        scene.model.open()
        #expect(scene.model.layout.mac.grid.columns == 2 && scene.model.layout.host.grid.columns == 2)
        return scene
    }

    @Test func arrowsWalkAGridAndCrossToTheOtherComputer() {
        let scene = fourEach()
        // Mac on the left, Host on the right; two columns each.
        #expect(scene.model.selection == .mac(1))
        let walk: [(Direction, OverviewCard.ID)] = [
            (.left, .mac(1)), (.up, .mac(1)), (.right, .mac(2)), (.right, .host("a")), (.right, .host("b")),
            (.right, .host("b")), (.down, .host("d")), (.left, .host("c")), (.left, .mac(4)), (.down, .mac(4)),
            (.up, .mac(2)),
        ]
        for (step, expected) in walk {
            scene.model.move(step)
            #expect(scene.model.selection == expected, "after \(step)")
        }
    }

    @Test func arrowsCrossUpAndDownWhenTheHostIsAbove() {
        let scene = Scene()
        scene.mac.windows = [macWindow(1), macWindow(2)]
        scene.session.windows = ["a", "b"].map { hostWindow($0) }
        scene.model.hostSide = .top
        scene.model.open()
        #expect(scene.model.layout.mac.grid.columns == 2)
        scene.model.move(.right)
        scene.model.move(.up)
        #expect(scene.model.selection == .host("b"))
        scene.model.move(.down)
        #expect(scene.model.selection == .mac(2))
    }

    @Test func arrowsDoNotCrossToAnEmptyComputer() {
        let scene = Scene()
        scene.mac.windows = [macWindow(1)]
        scene.model.open()
        scene.model.move(.right)
        #expect(scene.model.selection == .mac(1))
    }

    // MARK: Refresh

    @Test func picturesAreAskedForOnceASecondWhileOpenAndNeverTwiceAtOnce() async {
        let scene = Scene()
        scene.mac.refreshGate = Gate()
        scene.session.windows = [hostWindow("a")]
        scene.model.open()
        await scene.mac.refreshGate!.reached(1)

        // Reopened while the first answer is still on its way.
        scene.model.close()
        scene.model.open()
        await scene.settle()
        #expect(scene.mac.refreshes == 1)

        scene.mac.refreshGate!.open()
        await scene.settle()
        #expect(scene.mac.refreshes == 1)
        scene.elapse()
        await scene.mac.refreshGate!.reached(2)

        scene.model.close()
        scene.mac.refreshGate!.open()
        await scene.settle()
        scene.elapse()
        await scene.settle()
        #expect(scene.mac.refreshes == 2)
    }

    @Test func hostPicturesComeAtTheSizeOfTheCardsAndOnlyWhenReady() async {
        let scene = Scene()
        scene.session.state = .locked
        scene.session.windows = [hostWindow("a")]
        scene.model.scale = 2
        scene.model.open()
        await scene.settle()
        #expect(scene.session.pictureWidths.isEmpty)

        scene.session.state = .ready
        scene.elapse()
        await scene.settle()
        let card = scene.model.layout.host.grid.card.width
        let width = scene.session.pictureWidths.first ?? 0
        #expect(width >= min(640, Int(card * 2)) && width <= 640)
    }

    @Test func aSlowIconDoesNotHoldBackThePictures() async {
        let scene = Scene()
        scene.session.windows = [hostWindow("a")]
        scene.session.iconGate = Gate()
        scene.model.open()
        await scene.session.iconGate!.reached(1)
        #expect(scene.session.pictureWidths.count == 1)
        scene.model.close()
        scene.session.iconGate!.open()
    }

    @Test func iconsOfTheHostAreAskedForOnce() async {
        let scene = Scene()
        scene.session.windows = [hostWindow("a"), hostWindow("b"), hostWindow("c", app: "nautilus")]
        scene.session.icons = ["foot": Data([1])]
        scene.model.open()
        await scene.settle()
        scene.elapse()
        await scene.settle()
        #expect(scene.session.calls.sorted() == ["icon foot", "icon nautilus"])
        #expect(scene.card(.host("a"))?.icon == .png(Data([1])))
    }
}
