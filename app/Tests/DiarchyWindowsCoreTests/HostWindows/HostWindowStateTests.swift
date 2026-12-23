import DiarchyWindowsCore
import Testing

struct HostWindowStateTests {
    private typealias Size = HostWindowState.Size

    private static let size = Size(width: 800, height: 600, scale: 2)
    private static let wider = Size(width: 900, height: 600, scale: 2)
    private static let narrow = Size(width: 200, height: 120, scale: 2)
    /// What an application makes of its window by itself.
    private static let grown = Size(width: 800, height: 900, scale: 2)

    private static func placement(_ size: Size) -> Placement {
        Placement(
            address: "0x1", toplevel: "1", output: "DIARCHY-W2", x: 0, y: 0, width: size.width, height: size.height,
            scale: size.scale)
    }

    private static func error(_ code: String) -> HostRequestError { HostRequestError(code: code, message: "why") }

    /// A window that was taken and is shown.
    private static func live() -> HostWindowState {
        var state = HostWindowState()
        _ = state.handle(.sized(size))
        _ = state.handle(.settled)
        _ = state.handle(.answered(placement(size)))
        return state
    }

    @Test func aNewWindowIsTakenOnceItsSizeSettles() {
        var state = HostWindowState()
        #expect(state.handle(.sized(Self.size)) == [.settleLater])
        #expect(state.handle(.settled) == [.take(Self.size)])
        #expect(state.handle(.answered(Self.placement(Self.size))) == [.openStream(Self.placement(Self.size))])
    }

    @Test func aLaterSizeIsAskedForAndTheStreamMoves() {
        var state = Self.live()
        #expect(state.handle(.sized(Self.wider)) == [.settleLater])
        #expect(state.handle(.settled) == [.resize(Self.wider)])
        #expect(state.handle(.answered(Self.placement(Self.wider))) == [.updateStream(Self.placement(Self.wider))])
        #expect(state.handle(.settled) == [])
    }

    @Test func oneRequestAtATimeAndTheLastSizeWins() {
        var state = Self.live()
        _ = state.handle(.sized(Self.wider))
        _ = state.handle(.settled)
        _ = state.handle(.sized(Self.narrow))
        #expect(state.handle(.settled) == [])
        #expect(
            state.handle(.answered(Self.placement(Self.wider))) == [.updateStream(Self.placement(Self.wider)), .settleLater])
        #expect(state.handle(.settled) == [.resize(Self.narrow)])
    }

    /// An application may refuse a small size; asking again would not change its mind.
    @Test func aRefusedSizeIsNotAskedForAgain() {
        var state = Self.live()
        _ = state.handle(.sized(Self.narrow))
        _ = state.handle(.settled)
        #expect(state.handle(.answered(Self.placement(Self.wider))) == [.updateStream(Self.placement(Self.wider))])
        #expect(state.handle(.settled) == [])
    }

    @Test func aFailedResizeKeepsTheWindow() {
        var state = Self.live()
        _ = state.handle(.sized(Self.wider))
        _ = state.handle(.settled)
        #expect(state.handle(.refused(Self.error("hyprland"))) == [])
        #expect(state.handle(.ready) == [])
        #expect(state.handle(.closedByUser) == [.closeStream, .give, .close])
    }

    @Test func aSizeThatChangedWhileARefusedOneWasAskedIsStillAsked() {
        var state = Self.live()
        _ = state.handle(.sized(Self.wider))
        _ = state.handle(.settled)
        _ = state.handle(.sized(Self.narrow))
        #expect(state.handle(.refused(Self.error("hyprland"))) == [.settleLater])
        #expect(state.handle(.settled) == [.resize(Self.narrow)])
    }

    @Test func aSizeRefusedByALockedHostIsAskedAgainOnceItIsUnlocked() {
        var state = Self.live()
        _ = state.handle(.sized(Self.wider))
        _ = state.handle(.settled)
        #expect(state.handle(.refused(Self.error("locked"))) == [])
        #expect(state.handle(.hostLocked) == [])
        #expect(state.handle(.ready) == [.resize(Self.wider)])
        #expect(state.handle(.ready) == [])
    }

    @Test func aSizeThatWentThroughAfterTheLockIsNotAskedTwice() {
        var state = Self.live()
        _ = state.handle(.sized(Self.wider))
        _ = state.handle(.settled)
        _ = state.handle(.refused(Self.error("locked")))
        _ = state.handle(.sized(Self.narrow))
        _ = state.handle(.settled)
        _ = state.handle(.answered(Self.placement(Self.narrow)))
        #expect(state.handle(.ready) == [])
    }

    @Test func closingGivesTheWindowBack() {
        var state = Self.live()
        #expect(state.handle(.closedByUser) == [.closeStream, .give, .close])
        #expect(state.handle(.closedByUser) == [])
        #expect(state.handle(.sized(Self.wider)) == [])
    }

    /// Review focus 3: closed while the Host is still taking it. The window must not stay on the canvas.
    @Test func closingWhileItIsTakenGivesItBackAfterwards() {
        var state = HostWindowState()
        _ = state.handle(.sized(Self.size))
        _ = state.handle(.settled)
        #expect(state.handle(.closedByUser) == [.close])
        #expect(state.handle(.answered(Self.placement(Self.size))) == [.give])
    }

    @Test func closingWhileItIsResizedGivesItBackAfterwards() {
        var state = Self.live()
        _ = state.handle(.sized(Self.wider))
        _ = state.handle(.settled)
        #expect(state.handle(.closedByUser) == [.closeStream, .close])
        #expect(state.handle(.answered(Self.placement(Self.wider))) == [.give])
    }

    @Test func closingBeforeTheHostRefusesAsksNothing() {
        var state = HostWindowState()
        _ = state.handle(.sized(Self.size))
        _ = state.handle(.settled)
        _ = state.handle(.closedByUser)
        #expect(state.handle(.refused(Self.error("locked"))) == [])
    }

    @Test func aRefusedTakeIsShownAndTheCloseButtonAsksNothing() {
        var state = HostWindowState()
        _ = state.handle(.sized(Self.size))
        _ = state.handle(.settled)
        #expect(state.handle(.refused(Self.error("locked"))) == [.showFailure("why")])
        #expect(state.handle(.sized(Self.wider)) == [])
        #expect(state.handle(.closedByUser) == [.close])
    }

    @Test func aLostConnectionDimsAndTakesAgain() {
        var state = Self.live()
        #expect(state.handle(.streamClosed(reason: "disconnected")) == [.closeStream, .waiting(.connection)])
        #expect(state.handle(.connectionLost) == [])
        #expect(state.handle(.ready) == [.take(Self.size)])
        #expect(state.handle(.ready) == [])
        #expect(
            state.handle(.answered(Self.placement(Self.size))) == [.waiting(nil), .openStream(Self.placement(Self.size))])
    }

    /// The Mac wakes and the Host locked meanwhile: "Reconnecting" would be a lie that never ends.
    @Test func aLockedHostIsSaidSoAndTheWindowComesBackOnceItIsUnlocked() {
        var state = Self.live()
        _ = state.handle(.connectionLost)
        #expect(state.handle(.hostLocked) == [.waiting(.unlock)])
        #expect(state.handle(.hostLocked) == [])
        #expect(state.handle(.connectionLost) == [.waiting(.connection)])
        _ = state.handle(.hostLocked)
        #expect(state.handle(.ready) == [.take(Self.size)])
    }

    /// The list that says so can arrive after the refusal.
    @Test func aTakeRefusedByALockedHostAfterReconnectingWaits() {
        var state = Self.live()
        _ = state.handle(.connectionLost)
        _ = state.handle(.ready)
        #expect(state.handle(.refused(Self.error("locked"))) == [.waiting(.unlock)])
        #expect(state.handle(.ready) == [.take(Self.size)])
        #expect(state.handle(.refused(Self.error("locked"))) == [])
    }

    @Test func aLiveWindowIsNotDimmedByALockedHost() {
        var state = Self.live()
        #expect(state.handle(.hostLocked) == [])
    }

    /// Review focus 1: the connection dies during `take`.
    @Test func aConnectionLostWhileTakingIsRetried() {
        var state = HostWindowState()
        _ = state.handle(.sized(Self.size))
        _ = state.handle(.settled)
        #expect(state.handle(.connectionLost) == [.waiting(.connection)])
        #expect(state.handle(.refused(Self.error("disconnected"))) == [])
        #expect(state.handle(.ready) == [.take(Self.size)])
    }

    @Test func aTakeThatTimesOutIsRetried() {
        var state = HostWindowState()
        _ = state.handle(.sized(Self.size))
        _ = state.handle(.settled)
        #expect(state.handle(.refused(Self.error("timeout"))) == [.waiting(.connection)])
        #expect(state.handle(.ready) == [.take(Self.size)])
    }

    /// The Host does what it was asked even when the Mac stopped waiting: the window must not stay on the canvas.
    @Test func closingAfterATakeTimedOutGivesTheWindowBack() {
        var closedFirst = HostWindowState()
        _ = closedFirst.handle(.sized(Self.size))
        _ = closedFirst.handle(.settled)
        _ = closedFirst.handle(.closedByUser)
        #expect(closedFirst.handle(.refused(Self.error("timeout"))) == [.give])
        var closedLater = HostWindowState()
        _ = closedLater.handle(.sized(Self.size))
        _ = closedLater.handle(.settled)
        _ = closedLater.handle(.refused(Self.error("timeout")))
        #expect(closedLater.handle(.closedByUser) == [.give, .close])
    }

    /// Only the media channel dropped: the answer still comes, and the window is on the canvas.
    @Test func closingAWindowWhoseTakeWasAnsweredWhileWaitingGivesItBack() {
        var state = HostWindowState()
        _ = state.handle(.sized(Self.size))
        _ = state.handle(.settled)
        _ = state.handle(.connectionLost)
        #expect(state.handle(.answered(Self.placement(Self.size))) == [])
        #expect(state.handle(.closedByUser) == [.give, .close])
    }

    @Test func aSecondRequestWaitsForTheAnswerToTheFirst() {
        var state = HostWindowState()
        _ = state.handle(.sized(Self.size))
        _ = state.handle(.settled)
        _ = state.handle(.connectionLost)
        #expect(state.handle(.ready) == [])
        _ = state.handle(.answered(Self.placement(Self.size)))
        #expect(state.handle(.ready) == [.take(Self.size)])
    }

    /// Review focus 1: the connection dies during `resize`; the size asked for last is taken when it is back.
    @Test func aConnectionLostWhileResizingTakesTheNewSize() {
        var state = Self.live()
        _ = state.handle(.sized(Self.wider))
        _ = state.handle(.settled)
        #expect(state.handle(.connectionLost) == [.closeStream, .waiting(.connection)])
        #expect(state.handle(.refused(Self.error("disconnected"))) == [])
        #expect(state.handle(.ready) == [.take(Self.wider)])
    }

    @Test func aSizeChangedWhileReconnectingWaits() {
        var state = Self.live()
        _ = state.handle(.connectionLost)
        _ = state.handle(.sized(Self.wider))
        #expect(state.handle(.settled) == [])
        #expect(state.handle(.ready) == [.take(Self.wider)])
    }

    @Test func closingWhileReconnectingStillTriesToGiveItBack() {
        var state = Self.live()
        _ = state.handle(.connectionLost)
        #expect(state.handle(.closedByUser) == [.give, .close])
    }

    @Test func aWindowThatDoesNotExistAnyMoreClosesAfterReconnecting() {
        var state = Self.live()
        _ = state.handle(.connectionLost)
        _ = state.handle(.ready)
        #expect(state.handle(.refused(Self.error("not_found"))) == [.close])
    }

    @Test func aWindowThatGrowsByItselfIsFollowedAndPlacedAgain() {
        var state = Self.live()
        #expect(state.handle(.pictured(Self.grown)) == [.follow(Self.grown), .settleLater])
        _ = state.handle(.sized(Self.grown))
        #expect(state.handle(.settled) == [.resize(Self.grown)])
    }

    /// The Mac window cannot take the size, or a tiling window manager puts it back: the Host must still get a `resize`.
    @Test func aWindowThatGrewIsPlacedAgainAlsoWhenTheMacKeepsItsSize() {
        var state = Self.live()
        _ = state.handle(.pictured(Self.grown))
        #expect(state.handle(.settled) == [.resize(Self.size)])
    }

    /// Under a tiling window manager, an application that goes back to its own size after each `resize` would otherwise
    /// move the Mac window for ever.
    @Test func aSizeTheMacWindowDidNotKeepIsNotFollowedTwice() {
        var state = Self.live()
        _ = state.handle(.pictured(Self.grown))
        _ = state.handle(.settled)
        _ = state.handle(.answered(Self.placement(Self.size)))
        #expect(state.handle(.pictured(Self.grown)) == [.resize(Self.grown)])
        _ = state.handle(.answered(Self.placement(Self.grown)))
        #expect(state.handle(.pictured(Self.grown)) == [])
        #expect(state.handle(.settled) == [])
        #expect(state.handle(.ready) == [])
    }

    @Test func aNewSizeOfTheApplicationIsFollowedAgain() {
        var state = Self.live()
        _ = state.handle(.pictured(Self.grown))
        _ = state.handle(.sized(Self.grown))
        _ = state.handle(.settled)
        _ = state.handle(.answered(Self.placement(Self.grown)))
        #expect(state.handle(.pictured(Self.wider)) == [.follow(Self.wider), .settleLater])
    }

    /// An application that refuses a size says so in the answer; its pictures match it and nothing moves.
    @Test func aRefusedSizeIsNotAChangeByTheApplication() {
        var state = Self.live()
        _ = state.handle(.sized(Self.narrow))
        _ = state.handle(.settled)
        _ = state.handle(.answered(Self.placement(Self.wider)))
        #expect(state.handle(.pictured(Self.wider)) == [])
        #expect(state.handle(.pictured(Size(width: 901, height: 599, scale: 2))) == [])
    }

    /// The pictures can be of the old size while the Host is asked for a new one.
    @Test func picturesAreNotJudgedWhileTheSizeIsChanging() {
        var state = Self.live()
        _ = state.handle(.sized(Self.wider))
        #expect(state.handle(.pictured(Self.grown)) == [])
        _ = state.handle(.settled)
        #expect(state.handle(.pictured(Self.grown)) == [])
    }

    @Test func aWindowClosedOrMovedOnTheHostClosesWithoutGivingBack() {
        var state = Self.live()
        #expect(state.handle(.gone) == [.closeStream, .close])
    }

    /// The engine also says "closed" when it merely does not find the window. Giving back one that is gone does no harm,
    /// keeping one that is still there would leave it on the canvas.
    @Test func aStreamClosedByTheHostStillGivesTheWindowBack() {
        var state = Self.live()
        #expect(state.handle(.streamClosed(reason: "closed")) == [.give, .close])
        var resizing = Self.live()
        _ = resizing.handle(.sized(Self.wider))
        _ = resizing.handle(.settled)
        #expect(resizing.handle(.streamClosed(reason: "closed")) == [.close])
        #expect(resizing.handle(.answered(Self.placement(Self.wider))) == [.give])
    }

    @Test func aWindowThatGoesWhileItIsTakenIsNotGivenBack() {
        var state = HostWindowState()
        _ = state.handle(.sized(Self.size))
        _ = state.handle(.settled)
        #expect(state.handle(.gone) == [.close])
        #expect(state.handle(.answered(Self.placement(Self.size))) == [])
    }

    /// The engine could not capture it, for example without a video encoder. The window is still on the canvas.
    @Test func aStreamThatEndsWithAReasonShowsItAndClosingGivesBack() {
        var state = Self.live()
        #expect(state.handle(.streamClosed(reason: "No encoder")) == [.showFailure("No encoder")])
        #expect(state.handle(.closedByUser) == [.give, .close])
    }

    @Test func aWindowTheHostOpenedIsAlreadyThere() {
        var state = HostWindowState(opened: Self.placement(Self.size))
        #expect(state.handle(.sized(Self.size)) == [])
        #expect(state.handle(.pictured(Self.grown)) == [.follow(Self.grown), .settleLater])
        #expect(state.handle(.sized(Self.narrow)) == [.settleLater])
        #expect(state.handle(.settled) == [.resize(Self.narrow)])
    }
}
