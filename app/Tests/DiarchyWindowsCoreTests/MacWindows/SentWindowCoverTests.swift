import CoreGraphics
import DiarchyWindowsCore
import Foundation
import Testing

private let sent: CGWindowID = 7
private let card: CGWindowID = 90
private let frame = CGRect(x: 100, y: 30, width: 800, height: 600)

private func record(
    _ id: CGWindowID, layer: Int = 0, alpha: Double = 1, frame: CGRect = frame, onscreen: Bool = true
) -> WindowRecord {
    WindowRecord([
        kCGWindowNumber as String: Int(id), kCGWindowOwnerPID as String: 1, kCGWindowLayer as String: layer,
        kCGWindowAlpha as String: alpha, kCGWindowBounds as String: frame.dictionaryRepresentation, kCGWindowIsOnscreen as String: onscreen,
    ])!
}

struct SentWindowCoverTests {
    @Test func theCardLiesDirectlyOnTheWindow() {
        let cover = SentWindowCover()
        let place = cover.place(card: card, window: record(sent), attached: [], above: [record(50), record(card)], now: 1)
        #expect(place == .init(frame: frame, over: sent, floats: false, inOrder: true))
    }

    /// The application raised its window, or another one came in between.
    @Test(arguments: [[], [50], [card, 50]] as [[CGWindowID]])
    func aCardThatIsNotDirectlyOnTheWindowIsOrderedAgain(above: [CGWindowID]) {
        let place = SentWindowCover().place(card: card, window: record(sent), attached: [], above: above.map { record($0) }, now: 1)
        #expect(place?.over == sent && place?.inOrder == false)
    }

    @Test func aSheetIsCoveredAndAMenuIsNot() {
        let menu = record(20, layer: 101), sheet = record(21)
        let place = SentWindowCover().place(
            card: card, window: record(sent), attached: [menu, sheet], above: [menu, record(card), sheet], now: 1)
        #expect(place == .init(frame: frame, over: 21, floats: false, inOrder: true))
    }

    /// A child window can lie below its parent: a card over that one would be under the sent window.
    @Test func aChildWindowBelowTheWindowDoesNotPullTheCardDown() {
        let place = SentWindowCover().place(
            card: card, window: record(sent), attached: [record(22)], above: [record(card)], now: 1)
        #expect(place?.over == sent && place?.inOrder == true)
    }

    @Test func aWindowThatIsNotOnTheScreenHasNoCard() {
        let cover = SentWindowCover()
        #expect(cover.place(card: card, window: record(sent, onscreen: false), attached: [], above: [], now: 1) == nil)
        #expect(cover.place(card: card, window: nil, attached: [], above: [], now: 1) == nil)
    }

    /// Input from the Host brings the window to the front: the card is over it before that, so nothing shows in between.
    /// It does not stay there, where it would also hide other windows of the Mac.
    @Test func theCardFloatsOnlyWhileTheHostBringsTheWindowToTheFront() {
        var cover = SentWindowCover()
        cover.hostRaises(now: 5)
        let raised = cover.place(card: card, window: record(sent), attached: [], above: [record(card), record(50)], now: 5.4)
        #expect(raised == .init(frame: frame, over: sent, floats: true, inOrder: true))
        let later = cover.place(card: card, window: record(sent), attached: [], above: [record(card), record(50)], now: 5.6)
        #expect(later == .init(frame: frame, over: sent, floats: false, inOrder: false))
    }

    /// HyprMac keeps a floating window in front of the tiles with a live picture of it on a level of its own.
    @Test func aCopyOfTheWindowThatAWindowManagerShowsIsCoveredToo() {
        let copy = record(60, layer: 3), tile = record(50, frame: CGRect(x: 0, y: 30, width: 960, height: 1050))
        let place = SentWindowCover().place(
            card: card, window: record(sent), attached: [], above: [copy, tile, record(card)], now: 1)
        #expect(place?.floats == true)
    }

    /// The copy waits invisible until a tile covers the window; and another application's window can have the same place.
    @Test(arguments: [record(60, layer: 3, alpha: 0), record(61, layer: 0), record(62, layer: 3, frame: .zero)])
    func otherWindowsInFrontDoNotLiftTheCard(other: WindowRecord) {
        let place = SentWindowCover().place(
            card: card, window: record(sent), attached: [], above: [other, record(card)], now: 1)
        #expect(place == .init(frame: frame, over: sent, floats: false, inOrder: true))
    }

    /// Without the Host the window is only on the Mac, and must be usable there.
    @Test func aLostConnectionUncoversTheWindowAfterAWhile() {
        var cover = SentWindowCover()
        func isCovered(at now: TimeInterval) -> Bool {
            cover.place(card: card, window: record(sent), attached: [], above: [], now: now) != nil
        }
        cover.host(shows: false, now: 10)
        #expect(isCovered(at: 12.9), "a short cut does not flash the window")
        cover.host(shows: false, now: 12)
        #expect(!isCovered(at: 13.1), "the first moment counts")
        cover.host(shows: true, now: 20)
        #expect(isCovered(at: 60))
    }
}
