import DiarchyWindowsCore
import Testing

struct HostKeyTranslatorTests {
    private static let command: MacModifiers = [.command, .leftCommand]
    private static let shift: MacModifiers = [.shift, .leftShift]
    private static let control: MacModifiers = [.control, .leftControl]

    // macOS key codes.
    private static let a: UInt16 = 0, c: UInt16 = 8, q: UInt16 = 12, h: UInt16 = 4, m: UInt16 = 46, grave: UInt16 = 50

    private static func down(_ code: UInt16) -> MediaMessage { .key(code: code, pressed: true) }
    private static func up(_ code: UInt16) -> MediaMessage { .key(code: code, pressed: false) }

    /// A translator that has seen the keyboard once, as when its window becomes key.
    private static func focused(terminal: Bool = false) -> HostKeyTranslator {
        var keys = HostKeyTranslator(terminal: terminal, iso: false)
        _ = keys.focused([])
        return keys
    }

    @Test func theLocksAreSentWhenTheKeyboardArrives() {
        var keys = HostKeyTranslator(terminal: false, iso: false)
        #expect(keys.focused([.capsLock]) == [.locks(caps: true, num: true)])
        #expect(keys.modifiersChanged([.capsLock]) == [])
        #expect(keys.modifiersChanged([]) == [.locks(caps: false, num: true)])
        // Caps Lock is a state, never a key.
        #expect(keys.keyDown(keyCode: 57, flags: []) == [])
    }

    @Test func commandBecomesControl() {
        var keys = Self.focused()
        #expect(keys.modifiersChanged(Self.command) == [])
        #expect(keys.keyDown(keyCode: Self.c, flags: Self.command) == [Self.down(29), Self.down(46)])
        #expect(keys.keyUp(keyCode: Self.c, flags: Self.command) == [Self.up(46)])
        #expect(keys.modifiersChanged([]) == [Self.up(29)])
    }

    @Test func commandBecomesControlShiftInATerminal() {
        var keys = Self.focused(terminal: true)
        _ = keys.modifiersChanged(Self.command)
        #expect(keys.keyDown(keyCode: Self.c, flags: Self.command) == [Self.down(29), Self.down(42), Self.down(46)])
        #expect(keys.keyUp(keyCode: Self.c, flags: Self.command) == [Self.up(46), Self.up(42)])
        #expect(keys.modifiersChanged([]) == [Self.up(29)])
    }

    /// macOS may never report the key's release while Command is held, so it cannot outlive Command.
    @Test func commandReleasedBeforeItsKeyReleasesBoth() {
        var keys = Self.focused(terminal: true)
        _ = keys.modifiersChanged(Self.command)
        _ = keys.keyDown(keyCode: Self.c, flags: Self.command)
        #expect(keys.modifiersChanged([]) == [Self.up(46), Self.up(42), Self.up(29)])
        #expect(keys.keyUp(keyCode: Self.c, flags: []) == [])
    }

    /// Command-Tab, Command-H and the like must not reach the Host, and Super never does.
    @Test func commandAloneSendsNothing() {
        var keys = Self.focused()
        for flags in [Self.command, [], [.command, .rightCommand], []] as [MacModifiers] {
            #expect(keys.modifiersChanged(flags) == [])
        }
        #expect(keys.releaseAll() == [])
    }

    @Test func controlKeepsItsMeaning() {
        var keys = Self.focused(terminal: true)
        #expect(keys.modifiersChanged(Self.control) == [Self.down(29)])
        #expect(keys.keyDown(keyCode: Self.c, flags: Self.control) == [Self.down(46)])
        #expect(keys.keyUp(keyCode: Self.c, flags: Self.control) == [Self.up(46)])
        #expect(keys.modifiersChanged([]) == [Self.up(29)])
    }

    /// The physical Control stays down when Command, which also stands for Control, is released.
    @Test func releasingCommandDoesNotReleaseAHeldControl() {
        var keys = Self.focused()
        _ = keys.modifiersChanged(Self.control)
        _ = keys.modifiersChanged(Self.control.union(Self.command))
        _ = keys.keyDown(keyCode: Self.c, flags: Self.control.union(Self.command))
        #expect(keys.modifiersChanged(Self.control) == [Self.up(46)])
        #expect(keys.modifiersChanged([]) == [Self.up(29)])
    }

    @Test func theRightOptionIsAltGr() {
        var keys = Self.focused()
        #expect(keys.modifiersChanged([.option, .rightOption], keyCode: 61) == [Self.down(100)])
        #expect(keys.modifiersChanged([]) == [Self.up(100)])
        #expect(keys.modifiersChanged([.option, .leftOption], keyCode: 58) == [Self.down(56)])
    }

    @Test func eachShiftIsItsOwnKey() {
        var keys = Self.focused()
        #expect(keys.modifiersChanged([.shift, .leftShift], keyCode: 56) == [Self.down(42)])
        #expect(keys.modifiersChanged([.shift, .leftShift, .rightShift], keyCode: 60) == [Self.down(54)])
        #expect(keys.modifiersChanged([.shift, .rightShift], keyCode: 56) == [Self.up(42)])
        #expect(keys.modifiersChanged([]) == [Self.up(54)])
    }

    /// Events that other programs make carry no side.
    @Test func modifiersWithoutASideUseTheKeyThatChanged() {
        var keys = Self.focused()
        #expect(keys.modifiersChanged([.shift], keyCode: 60) == [Self.down(54)])
        #expect(keys.modifiersChanged([.shift]) == [])
        #expect(keys.modifiersChanged([]) == [Self.up(54)])
    }

    @Test func modifiersFollowTheFlagsOfEachEventWhenAChangeWasMissed() {
        var keys = Self.focused()
        #expect(keys.keyDown(keyCode: Self.a, flags: Self.shift) == [Self.down(42), Self.down(30)])
        #expect(keys.keyUp(keyCode: Self.a, flags: []) == [Self.up(30), Self.up(42)])
    }

    @Test func theHostRepeatsKeysByItself() {
        var keys = Self.focused()
        _ = keys.keyDown(keyCode: Self.a, flags: [])
        #expect(keys.keyDown(keyCode: Self.a, flags: []) == [])
        #expect(keys.keyUp(keyCode: Self.a, flags: []) == [Self.up(30)])
        #expect(keys.keyUp(keyCode: Self.a, flags: []) == [])
    }

    @Test func theKeysOfAnISOKeyboardAreByPosition() {
        var keys = HostKeyTranslator(terminal: false, iso: true)
        _ = keys.modifiersChanged([])
        #expect(keys.keyDown(keyCode: 10, flags: []) == [Self.down(41)])
        #expect(keys.keyDown(keyCode: 50, flags: []) == [Self.down(86)])
        // The Fn key has no place on the Host.
        #expect(keys.keyDown(keyCode: 63, flags: []) == [])
    }

    @Test func commandClickIsControlClick() {
        var keys = Self.focused(terminal: true)
        _ = keys.modifiersChanged(Self.command)
        #expect(
            keys.button(272, pressed: true, flags: Self.command) == [Self.down(29), .button(code: 272, pressed: true)])
        #expect(keys.button(272, pressed: false, flags: Self.command) == [.button(code: 272, pressed: false)])
        #expect(keys.modifiersChanged([]) == [Self.up(29)])
    }

    @Test func commandScrollIsControlScroll() {
        var keys = Self.focused()
        #expect(keys.wheel(flags: Self.command) == [Self.down(29)])
        #expect(keys.wheel(flags: []) == [Self.up(29)])
    }

    @Test func losingTheKeyboardReleasesEverything() {
        var keys = Self.focused()
        _ = keys.modifiersChanged(Self.shift)
        _ = keys.keyDown(keyCode: Self.a, flags: Self.shift)
        _ = keys.button(273, pressed: true, flags: Self.shift)
        #expect(keys.releaseAll() == [.button(code: 273, pressed: false), Self.up(30), Self.up(42)])
        #expect(keys.releaseAll() == [])
        #expect(keys.keyUp(keyCode: Self.a, flags: []) == [])
        // Caps Lock may have changed elsewhere: it is sent again with the next focus.
        #expect(keys.focused([]) == [.locks(caps: false, num: true)])
    }

    @Test(arguments: [
        (q, "q", [MacModifiers.command]), (h, "h", [.command]), (h, "h", [.command, .option]), (m, "m", [.command]),
        (grave, "`", [.command]), (grave, "~", [.command, .shift]), (UInt16(48), "\t", [.command]),
    ])
    func theMacKeepsItsOwnCombinations(_ code: UInt16, _ characters: String, _ flags: [MacModifiers]) {
        #expect(HostKeyTranslator.staysWithMac(keyCode: code, characters: characters, flags: MacModifiers(flags), iso: false))
    }

    @Test(arguments: [
        (q, "q", [MacModifiers.control]), (h, "H", [.command, .shift]), (c, "c", [.command]), (UInt16(13), "w", [.command]),
        (m, "M", [.command, .shift]), (q, "q", []),
    ])
    func otherCombinationsGoToTheHost(_ code: UInt16, _ characters: String, _ flags: [MacModifiers]) {
        #expect(!HostKeyTranslator.staysWithMac(keyCode: code, characters: characters, flags: MacModifiers(flags), iso: false))
    }
}
