import CoreGraphics
import DiarchyWindowsCore
import Testing

private let control: UInt16 = 29, shift: UInt16 = 42, altGr: UInt16 = 100, superKey: UInt16 = 125
private let c: UInt16 = 46, q: UInt16 = 16, tab: UInt16 = 15, keypad8: UInt16 = 72
private let macCommand: UInt16 = 55, macControl: UInt16 = 59, macShift: UInt16 = 56, macC: UInt16 = 8

private func press(_ translator: inout MacKeyTranslator, _ codes: UInt16...) -> [MacKey] {
    codes.flatMap { translator.key(code: $0, pressed: true) }
}

private func release(_ translator: inout MacKeyTranslator, _ codes: UInt16...) -> [MacKey] {
    codes.flatMap { translator.key(code: $0, pressed: false) }
}

/// The key codes that are down after these events, as the application sees them.
private func down(_ events: [MacKey]) -> Set<UInt16> {
    events.reduce(into: []) { held, event in
        if event.pressed { held.insert(event.keyCode) } else { held.remove(event.keyCode) }
    }
}

struct MacKeyTranslatorTests {
    @Test func controlIsCommandOutsideATerminal() {
        var translator = MacKeyTranslator(terminal: false, iso: false)
        let events = press(&translator, control, c)
        #expect(events.map(\.keyCode) == [macCommand, macC])
        #expect(events[1].flags.contains(.maskCommand))
        #expect(!events[1].flags.contains(.maskControl))
    }

    @Test func controlStaysControlInATerminal() {
        var translator = MacKeyTranslator(terminal: true, iso: false)
        let events = press(&translator, control, c)
        #expect(events.map(\.keyCode) == [macControl, macC])
        #expect(events[1].flags.contains(.maskControl))
        #expect(!events[1].flags.contains(.maskCommand))
    }

    @Test func controlShiftIsCommandInATerminal() {
        var translator = MacKeyTranslator(terminal: true, iso: false)
        var events = press(&translator, control, shift, c)
        #expect(events.last?.keyCode == macC)
        #expect(events.last?.flags.contains(.maskCommand) == true)
        #expect(events.last?.flags.intersection([.maskControl, .maskShift]) == [])
        #expect(down(events) == [macCommand, macC])
        events += release(&translator, c, shift)
        #expect(down(events) == [macControl])
        events += release(&translator, control)
        #expect(down(events).isEmpty)
    }

    @Test(arguments: [false, true])
    func controlTabStaysControlTab(terminal: Bool) {
        var translator = MacKeyTranslator(terminal: terminal, iso: false)
        let events = press(&translator, control, tab)
        #expect(events.last?.flags.contains(.maskControl) == true)
        #expect(events.last?.flags.contains(.maskCommand) == false)
        #expect(down(events) == [macControl, 48])
    }

    @Test func superIsCommandAndAltGrIsTheRightOption() {
        var translator = MacKeyTranslator(terminal: true, iso: false)
        #expect(press(&translator, superKey).map(\.keyCode) == [macCommand])
        _ = release(&translator, superKey)
        let events = press(&translator, altGr, q)
        #expect(events.map(\.keyCode) == [61, 12])
        #expect(events[1].flags.contains(.maskAlternate))
        #expect(events[1].flags.rawValue & 0x40 != 0, "the right Option")
    }

    /// Two Controls share one Command: letting go of one of them keeps it down.
    @Test func leftAndRightModifiersAreKeptApart() {
        var translator = MacKeyTranslator(terminal: false, iso: false)
        var events = press(&translator, shift, 54)
        events += release(&translator, shift)
        #expect(down(events) == [60])
        #expect(translator.flags.contains(.maskShift))
    }

    @Test func capsLockTravelsAsAStateAndNotAsAKey() {
        var translator = MacKeyTranslator(terminal: false, iso: false)
        translator.locks(caps: true, num: true)
        #expect(press(&translator, 58).isEmpty)
        #expect(press(&translator, c).first?.flags.contains(.maskAlphaShift) == true)
    }

    @Test func keypadFollowsNumLock() {
        var translator = MacKeyTranslator(terminal: false, iso: false)
        translator.locks(caps: false, num: true)
        #expect(press(&translator, keypad8).map(\.keyCode) == [91])
        translator.locks(caps: false, num: false)
        // Released as the key it was pressed as.
        #expect(release(&translator, keypad8).map(\.keyCode) == [91])
        #expect(press(&translator, keypad8).map(\.keyCode) == [126])
    }

    @Test func theLastPressedKeyRepeatsUntilItIsReleased() {
        var translator = MacKeyTranslator(terminal: false, iso: false)
        _ = press(&translator, c, q)
        #expect(translator.repeatingKey == q)
        let repeated = translator.repeatKey()
        #expect(repeated.map(\.keyCode) == [12])
        #expect(repeated.first?.pressed == true)
        _ = release(&translator, c)
        #expect(translator.repeatingKey == q)
        _ = release(&translator, q)
        #expect(translator.repeatingKey == nil)
        _ = press(&translator, shift)
        #expect(translator.repeatingKey == nil)
    }

    /// When the network stops, the keys go up and the modifiers stay.
    @Test func keysAreReleasedWithoutTheModifiers() {
        var translator = MacKeyTranslator(terminal: false, iso: false)
        var events = press(&translator, shift, c, q)
        events += translator.releaseKeys()
        #expect(down(events) == [macShift])
        #expect(translator.flags.contains(.maskShift))
        #expect(!translator.hasKeysDown)
        #expect(translator.repeatingKey == nil)
        #expect(release(&translator, c, q).isEmpty, "the late release")
    }

    @Test func releaseAllLeavesNothingDown() {
        var translator = MacKeyTranslator(terminal: true, iso: false)
        var events = press(&translator, control, shift, altGr, c, q)
        let released = translator.releaseAll()
        events += released
        #expect(down(events).isEmpty)
        #expect(released.last?.flags.intersection([.maskCommand, .maskControl, .maskShift, .maskAlternate]) == [])
        #expect(translator.releaseAll().isEmpty)
        #expect(translator.repeatingKey == nil)
    }

    @Test func aKeyPressedTwiceOrNeverPressedIsIgnored() {
        var translator = MacKeyTranslator(terminal: false, iso: false)
        _ = press(&translator, c)
        #expect(press(&translator, c).isEmpty)
        #expect(release(&translator, q).isEmpty)
        #expect(press(&translator, 600).isEmpty)
    }

    @Test func theKeyAboveTabFollowsTheKeyboard() {
        var iso = MacKeyTranslator(terminal: false, iso: true)
        #expect(press(&iso, 41).map(\.keyCode) == [10])
    }
}
