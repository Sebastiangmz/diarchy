import DiarchyWindowsCore
import Foundation
import Testing

private typealias Flow = PictureFlow<String>

struct PictureFlowTests {
    @Test func atMostTwoPicturesAreOnTheWay() {
        var flow = Flow()
        #expect(flow.offer("a") == Flow.Send(sequence: 1, picture: "a", keyFrame: true))
        #expect(flow.offer("b") == Flow.Send(sequence: 2, picture: "b", keyFrame: false))
        #expect(flow.offer("c") == nil)
        #expect(flow.offer("d") == nil)
        #expect(flow.acknowledge(1) == Flow.Send(sequence: 3, picture: "d", keyFrame: false), "the newest one")
        #expect(flow.acknowledge(2) == nil, "d was sent once")
    }

    @Test func anAcknowledgementCoversTheOnesBefore() {
        var flow = Flow()
        _ = flow.offer("a")
        _ = flow.offer("b")
        #expect(flow.acknowledge(2) == nil)
        #expect(flow.offer("c") != nil)
        #expect(flow.offer("d") != nil)
    }

    @Test func aStillWindowGivesAKeyFrameWhenAsked() {
        var flow = Flow()
        _ = flow.offer("a")
        #expect(flow.acknowledge(1) == nil)
        #expect(flow.wantKeyFrame() == Flow.Send(sequence: 2, picture: "a", keyFrame: true))
        #expect(flow.wantKeyFrame() == Flow.Send(sequence: 3, picture: "a", keyFrame: true))
        #expect(flow.wantKeyFrame() == nil, "no room")
        #expect(flow.acknowledge(2) == Flow.Send(sequence: 4, picture: "a", keyFrame: true))
    }

    /// A picture the encoder lost frees its place, and the sink needs a key frame.
    @Test func aLostPictureIsSentAgainAsAKeyFrame() {
        var flow = Flow()
        _ = flow.offer("a")
        #expect(flow.lost(1) == Flow.Send(sequence: 2, picture: "a", keyFrame: true))
    }

    @Test func aNewSinkStartsWithAKeyFrameAndAllItsRoom() {
        var flow = Flow()
        _ = flow.offer("a")
        _ = flow.offer("b")
        #expect(flow.restart() == Flow.Send(sequence: 3, picture: "b", keyFrame: true))
        #expect(flow.offer("c") == Flow.Send(sequence: 4, picture: "c", keyFrame: false))
    }

    @Test func lengthPrefixedUnitsBecomeStartCodes() {
        let units = Data([0, 0, 0, 2, 0x26, 0x01, 0, 0, 0, 1, 0x50])
        let start = Data([0, 0, 0, 1])
        var expected = Data()
        for unit: [UInt8] in [[0x40], [0x42], [0x26, 0x01], [0x50]] { expected += start + Data(unit) }
        let stream = AnnexB.stream(units, lengthSize: 4, parameterSets: [Data([0x40]), Data([0x42])])
        #expect(stream == expected)
    }

    @Test(arguments: [Data([0, 0, 0, 9, 1]), Data([0, 0, 1]), Data([0, 0, 0, 0])])
    func brokenUnitsAreRefused(units: Data) {
        #expect(AnnexB.stream(units, lengthSize: 4, parameterSets: []) == nil)
    }
}
