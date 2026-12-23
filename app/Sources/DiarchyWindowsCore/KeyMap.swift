/// Physical keys: macOS virtual key codes and Linux evdev codes. Positions, never characters.
public enum KeyMap {
    /// `iso`: the keyboard has the extra key next to the left Shift. macOS exchanges the codes of that key and of the one
    /// above Tab on such keyboards.
    public static func evdev(macKeyCode: UInt16, iso: Bool) -> UInt16? {
        if iso, macKeyCode == 10 { return 41 }
        if iso, macKeyCode == 50 { return 86 }
        return toEvdev[macKeyCode]
    }

    public static func macKeyCode(evdev: UInt16, iso: Bool) -> UInt16? {
        if iso, evdev == 41 { return 10 }
        if iso, evdev == 86 { return 50 }
        return toMac[evdev]
    }

    private static let toMac = Dictionary(uniqueKeysWithValues: toEvdev.map { ($1, $0) })

    private static let toEvdev: [UInt16: UInt16] = [
        // Letters
        0: 30, 11: 48, 8: 46, 2: 32, 14: 18, 3: 33, 5: 34, 4: 35, 34: 23, 38: 36, 40: 37, 37: 38, 46: 50,
        45: 49, 31: 24, 35: 25, 12: 16, 15: 19, 1: 31, 17: 20, 32: 22, 9: 47, 13: 17, 7: 45, 16: 21, 6: 44,
        // Digits and signs
        18: 2, 19: 3, 20: 4, 21: 5, 23: 6, 22: 7, 26: 8, 28: 9, 25: 10, 29: 11, 27: 12, 24: 13,
        33: 26, 30: 27, 41: 39, 39: 40, 50: 41, 42: 43, 43: 51, 47: 52, 44: 53, 10: 86, 93: 124, 94: 89,
        // Editing
        36: 28, 48: 15, 49: 57, 51: 14, 53: 1, 114: 110, 117: 111, 115: 102, 119: 107, 116: 104, 121: 109,
        123: 105, 124: 106, 125: 108, 126: 103, 110: 127, 102: 123, 104: 122,
        // Modifiers
        55: 125, 54: 126, 56: 42, 60: 54, 57: 58, 58: 56, 61: 100, 59: 29, 62: 97,
        // Function keys
        122: 59, 120: 60, 99: 61, 118: 62, 96: 63, 97: 64, 98: 65, 100: 66, 101: 67, 109: 68, 103: 87, 111: 88,
        105: 183, 107: 184, 113: 185, 106: 186, 64: 187, 79: 188, 80: 189, 90: 190, 72: 115, 73: 114, 74: 113,
        // Keypad
        71: 69, 81: 117, 75: 98, 67: 55, 78: 74, 69: 78, 76: 96, 65: 83, 95: 121,
        82: 82, 83: 79, 84: 80, 85: 81, 86: 75, 87: 76, 88: 77, 89: 71, 91: 72, 92: 73,
    ]
}
