import DiarchyWindowsCore
import Testing

struct KeyMapTests {
    @Test(arguments: [false, true])
    func everyKeyComesBackFromTheOtherSide(iso: Bool) {
        let known = (UInt16(0)...127).filter { KeyMap.evdev(macKeyCode: $0, iso: iso) != nil }
        #expect(known.count > 100)
        for key in known {
            #expect(KeyMap.evdev(macKeyCode: key, iso: iso).flatMap { KeyMap.macKeyCode(evdev: $0, iso: iso) } == key)
        }
    }

    /// The key above Tab is `KEY_GRAVE` on every keyboard.
    @Test func keyAboveTabDependsOnTheKeyboard() {
        #expect(KeyMap.evdev(macKeyCode: 50, iso: false) == 41)
        #expect(KeyMap.evdev(macKeyCode: 10, iso: true) == 41)
        #expect(KeyMap.evdev(macKeyCode: 50, iso: true) == 86)
    }
}
