import DiarchyWindowsCore
import Foundation
import Testing

struct WireTests {
    private static let placement = Placement(
        address: "0x5645", toplevel: "18000003", output: "DIARCHY-W2", x: -514, y: -19548, width: 500, height: 350, scale: 2)

    static let messages: [MediaMessage] = [
        .hello(protocol: 1, version: "0.3.0"), .ping(token: 7), .pong(token: .max, microseconds: 1_798_015_228_539_287),
        .capture(placement), .geometry(placement),
        .show(
            ShowRequest(
                title: "Notas — ñ", app: "Notes", appID: "com.apple.Notes", width: 800, height: 600, scale: 2, terminal: false)),
        .close(reason: "closed"),
        .video(
            VideoPicture(
                sequence: 4_000_000_000, capturedAt: 1_798_015_228_539_287, width: 2800, height: 1720, isKeyFrame: true,
                data: Data([0, 0, 0, 1, 0x40]))),
        .title("zsh — ñandú"), .cursor(.hidden), .cursor(.arrow),
        .cursor(.picture(hotspotX: 3, hotspotY: -1, width: 2, height: 1, scale: 2, pixels: Data(repeating: 9, count: 8))),
        .acknowledge(sequence: 12), .keyFrameRequest, .pointer(x: 499.5, y: -0.25), .pointerLeft,
        .button(code: 272, pressed: true),
        .wheel(WheelMotion(dx: 0, dy: -12.5, stepsX: 0, stepsY: -120, source: .wheel)),
        .wheel(WheelMotion(dx: 0, dy: 0, source: .fingersLifted)), .key(code: 30, pressed: false),
        .locks(caps: true, num: false), .focus(true), .viewSize(width: 875, height: 625),
    ]

    @Test(arguments: messages)
    func everyMessageSurvivesTheWire(_ message: MediaMessage) throws {
        var reader = WireReader()
        let frames = try reader.read(message.frame(stream: 41).encoded())
        #expect(frames.count == 1)
        #expect(frames[0].stream == 41)
        #expect(try MediaMessage(frames[0]) == message)
    }

    /// The bytes that the engine, written in C, has to produce and read.
    @Test func layoutIsTheOneOfTheSpec() {
        #expect(MediaMessage.key(code: 0x1E, pressed: true).frame(stream: 2).encoded() == Data([0, 0, 0, 3, 0x4B, 0, 0, 0, 2, 0, 0x1E, 1]))
        #expect(
            MediaMessage.pointer(x: 1, y: -1).frame(stream: 1).encoded()
                == Data([0, 0, 0, 8, 0x4D, 0, 0, 0, 1, 0, 0, 1, 0, 0xFF, 0xFF, 0xFF, 0]))
        #expect(
            MediaMessage.video(
                VideoPicture(sequence: 1, capturedAt: 2, width: 3, height: 4, isKeyFrame: true, data: Data([0xAA]))
            ).frame(stream: 0).payload == Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 3, 0, 4, 1, 0xAA]))
    }

    @Test func framesMayArriveInAnyPieces() throws {
        let all = Self.messages.enumerated().map { $1.frame(stream: UInt32($0)) }
        let bytes = all.reduce(into: Data()) { $0.append($1.encoded()) }
        for size in [1, 2, 9, 10, 64] {
            var reader = WireReader(), frames: [WireFrame] = [], rest = bytes
            while !rest.isEmpty {
                frames += try reader.read(Data(rest.prefix(size)))
                rest = rest.dropFirst(size)
            }
            #expect(frames == all)
        }
    }

    @Test func aHugeSizeIsRefusedBeforeItsBytesArrive() {
        var reader = WireReader()
        #expect(throws: WireError.payloadTooLarge(WireFrame.maxPayload + 1)) {
            try reader.read(Data([2, 0, 0, 1, 0x56, 0, 0, 0, 1]))
        }
    }

    @Test(arguments: "PpCGSXVUAMBWKNFZH".utf8)
    func aShortPayloadIsMalformed(type: UInt8) {
        #expect(throws: WireError.malformed(type: type)) { try MediaMessage(WireFrame(type: type, stream: 1)) }
    }

    /// Sizes are divided by the scale, so a zero from a broken Host must not get that far.
    @Test(arguments: ["width", "height", "scale"])
    func aPlacementWithoutSizeIsMalformed(field: String) throws {
        let good = MediaMessage.capture(Self.placement).frame(stream: 1)
        var object = try #require(try JSONSerialization.jsonObject(with: good.payload) as? [String: Any])
        object[field] = 0
        let bad = WireFrame(type: good.type, stream: 1, payload: try JSONSerialization.data(withJSONObject: object))
        #expect(throws: WireError.malformed(type: good.type)) { try MediaMessage(bad) }
    }

    @Test func aCursorWithMissingPixelsIsMalformed() {
        let whole = MediaMessage.cursor(
            .picture(hotspotX: 0, hotspotY: 0, width: 2, height: 2, scale: 1, pixels: Data(count: 16))
        ).frame(stream: 1)
        let short = WireFrame(type: whole.type, stream: 1, payload: whole.payload.dropLast())
        #expect(throws: WireError.malformed(type: whole.type)) { try MediaMessage(short) }
    }

    @Test func anUnknownTypeIsIgnored() throws {
        #expect(try MediaMessage(WireFrame(type: UInt8(ascii: "?"), stream: 1, payload: Data([1]))) == nil)
    }

    @Test func hostWindowsUseTheNamesOfTheControlChannel() throws {
        let line = """
            {"address":"0x5645","toplevel":"1800001a","class":"foot","title":"~","workspace":"3","monitor":"eDP-1",\
            "width":749,"height":816,"focused":true,"terminal":true,"taken":false,"later":1}
            """
        let window = try JSONDecoder().decode(HostWindow.self, from: Data(line.utf8))
        #expect(
            window
                == HostWindow(
                    address: "0x5645", toplevel: "1800001a", applicationClass: "foot", title: "~", workspace: "3",
                    monitor: "eDP-1", width: 749, height: 816, focused: true, terminal: true, taken: false))
    }
}
