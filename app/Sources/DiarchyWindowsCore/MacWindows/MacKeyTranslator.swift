import CoreGraphics

/// One key event to post on the Mac. A modifier key is posted the same way and arrives as a change of flags.
public struct MacKey: Equatable, Sendable {
    public var keyCode: UInt16
    public var pressed: Bool
    /// The modifiers that are down once this event happened.
    public var flags: CGEventFlags
}

/// The keys of the Host's keyboard, as the application on the Mac must get them. Spec section 8.3: outside a terminal Control
/// is Command; in a terminal Control stays and Control + Shift is Command; Super is Command. Control + Tab is the same on both
/// computers and Command + Tab does nothing in an application, so Tab keeps its Control.
public struct MacKeyTranslator: Sendable {
    private let terminal: Bool
    /// The Mac's keyboard has the extra key next to the left Shift.
    private let iso: Bool
    private var capsLock = false
    private var numLock = true
    /// Evdev codes of the modifiers that are down on the Host.
    private var heldModifiers: Set<UInt16> = []
    /// The modifiers the application has been told are down.
    private var modifiers: Set<Modifier> = []
    /// Evdev code to the key code it was pressed as.
    private var keys: [UInt16: UInt16] = [:]

    /// The key that repeats while it is down: the last one pressed, never a modifier.
    public private(set) var repeatingKey: UInt16?

    public init(terminal: Bool, iso: Bool) {
        self.terminal = terminal
        self.iso = iso
    }

    public var flags: CGEventFlags {
        modifiers.reduce(into: capsLock ? CGEventFlags.maskAlphaShift : []) { $0.formUnion($1.flags) }
    }

    public mutating func locks(caps: Bool, num: Bool) {
        capsLock = caps
        numLock = num
    }

    public mutating func key(code: UInt16, pressed: Bool) -> [MacKey] {
        // Caps Lock is a state (`locks`); a posted Caps Lock key would not switch anything.
        if code == Evdev.capsLock { return [] }
        if Evdev.modifiers.contains(code) {
            guard heldModifiers.contains(code) != pressed else { return [] }
            if pressed { heldModifiers.insert(code) } else { heldModifiers.remove(code) }
            return settle()
        }
        if !pressed {
            guard let keyCode = keys.removeValue(forKey: code) else { return [] }
            if repeatingKey == code { repeatingKey = nil }
            return [MacKey(keyCode: keyCode, pressed: false, flags: flags)]
        }
        let position = numLock ? code : Evdev.withoutNumLock[code] ?? code
        guard keys[code] == nil, let keyCode = KeyMap.macKeyCode(evdev: position, iso: iso) else { return [] }
        var events = move(to: wanted(for: code))
        keys[code] = keyCode
        repeatingKey = code
        events.append(MacKey(keyCode: keyCode, pressed: true, flags: flags))
        return events
    }

    /// The repeating key once more. It is an ordinary press: macOS drops posted events that are marked as repeats.
    public mutating func repeatKey() -> [MacKey] {
        guard let code = repeatingKey, let keyCode = keys[code] else { return [] }
        var events = move(to: wanted(for: code))
        events.append(MacKey(keyCode: keyCode, pressed: true, flags: flags))
        return events
    }

    /// Tells the application the modifiers as they are held now. A key can have changed them (Control + Tab); the pointer
    /// needs them back before a click.
    public mutating func settle() -> [MacKey] { move(to: wanted(for: nil)) }

    /// A key other than a modifier is down.
    public var hasKeysDown: Bool { !keys.isEmpty }

    /// Lets go of the keys and keeps the modifiers. A later release of one of these keys does nothing.
    public mutating func releaseKeys() -> [MacKey] {
        let events = keys.sorted { $0.key < $1.key }.map { MacKey(keyCode: $0.value, pressed: false, flags: flags) }
        keys = [:]
        repeatingKey = nil
        return events
    }

    public mutating func releaseAll() -> [MacKey] {
        let events = releaseKeys()
        heldModifiers = []
        return events + move(to: [])
    }

    private func wanted(for key: UInt16?) -> Set<Modifier> {
        var wanted: Set<Modifier> = []
        for code in heldModifiers {
            switch code {
            case Evdev.leftControl: wanted.insert(terminal || key == Evdev.tab ? .leftControl : .leftCommand)
            case Evdev.rightControl: wanted.insert(terminal || key == Evdev.tab ? .rightControl : .rightCommand)
            case Evdev.leftShift: wanted.insert(.leftShift)
            case Evdev.rightShift: wanted.insert(.rightShift)
            case Evdev.leftAlt: wanted.insert(.leftOption)
            case Evdev.rightAlt: wanted.insert(.rightOption)
            case Evdev.leftSuper: wanted.insert(.leftCommand)
            default: wanted.insert(.rightCommand)
            }
        }
        let controls: Set<Modifier> = [.leftControl, .rightControl], shifts: Set<Modifier> = [.leftShift, .rightShift]
        if terminal, let key, key != Evdev.tab, !wanted.isDisjoint(with: controls), !wanted.isDisjoint(with: shifts) {
            wanted.subtract(controls.union(shifts))
            wanted.insert(.leftCommand)
        }
        return wanted
    }

    private mutating func move(to wanted: Set<Modifier>) -> [MacKey] {
        var events: [MacKey] = []
        for modifier in modifiers.subtracting(wanted).sorted() {
            modifiers.remove(modifier)
            events.append(MacKey(keyCode: modifier.rawValue, pressed: false, flags: flags))
        }
        for modifier in wanted.subtracting(modifiers).sorted() {
            modifiers.insert(modifier)
            events.append(MacKey(keyCode: modifier.rawValue, pressed: true, flags: flags))
        }
        return events
    }

    /// The raw value is the macOS key code.
    private enum Modifier: UInt16, Comparable {
        case rightCommand = 54, leftCommand = 55, leftShift = 56, leftOption = 58, leftControl = 59
        case rightShift = 60, rightOption = 61, rightControl = 62

        /// The general flag and the bit that says which side, as a keyboard sends them.
        var flags: CGEventFlags {
            switch self {
            case .leftCommand: [.maskCommand, CGEventFlags(rawValue: 0x8)]
            case .rightCommand: [.maskCommand, CGEventFlags(rawValue: 0x10)]
            case .leftShift: [.maskShift, CGEventFlags(rawValue: 0x2)]
            case .rightShift: [.maskShift, CGEventFlags(rawValue: 0x4)]
            case .leftOption: [.maskAlternate, CGEventFlags(rawValue: 0x20)]
            case .rightOption: [.maskAlternate, CGEventFlags(rawValue: 0x40)]
            case .leftControl: [.maskControl, CGEventFlags(rawValue: 0x1)]
            case .rightControl: [.maskControl, CGEventFlags(rawValue: 0x2000)]
            }
        }

        static func < (left: Modifier, right: Modifier) -> Bool { left.rawValue < right.rawValue }
    }

    private enum Evdev {
        static let tab: UInt16 = 15, leftControl: UInt16 = 29, leftShift: UInt16 = 42, rightShift: UInt16 = 54
        static let leftAlt: UInt16 = 56, capsLock: UInt16 = 58, rightControl: UInt16 = 97, rightAlt: UInt16 = 100
        static let leftSuper: UInt16 = 125, rightSuper: UInt16 = 126
        static let modifiers: Set<UInt16> = [
            leftControl, rightControl, leftShift, rightShift, leftAlt, rightAlt, leftSuper, rightSuper,
        ]
        /// What the keypad types when Num Lock is off: Home, the arrows, Page Up and so on.
        static let withoutNumLock: [UInt16: UInt16] = [
            71: 102, 72: 103, 73: 104, 75: 105, 77: 106, 79: 107, 80: 108, 81: 109, 82: 110, 83: 111,
        ]
    }
}
