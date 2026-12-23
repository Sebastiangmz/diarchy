/// The modifier flags of a Mac event, with the bits that tell the two sides apart. Same values as `NSEvent.ModifierFlags`.
public struct MacModifiers: OptionSet, Sendable {
    public let rawValue: UInt

    public init(rawValue: UInt) { self.rawValue = rawValue }

    public static let capsLock = MacModifiers(rawValue: 1 << 16)
    public static let shift = MacModifiers(rawValue: 1 << 17)
    public static let control = MacModifiers(rawValue: 1 << 18)
    public static let option = MacModifiers(rawValue: 1 << 19)
    public static let command = MacModifiers(rawValue: 1 << 20)
    public static let leftControl = MacModifiers(rawValue: 0x1)
    public static let leftShift = MacModifiers(rawValue: 0x2)
    public static let rightShift = MacModifiers(rawValue: 0x4)
    public static let leftCommand = MacModifiers(rawValue: 0x8)
    public static let rightCommand = MacModifiers(rawValue: 0x10)
    public static let leftOption = MacModifiers(rawValue: 0x20)
    public static let rightOption = MacModifiers(rawValue: 0x40)
    public static let rightControl = MacModifiers(rawValue: 0x2000)
}

/// Turns the keys and buttons of a Mac window into those of the Host window it shows. Spec section 8.3.
///
/// Command stands for Control (in a terminal for Control and Shift, so that Command-C copies there too). It is pressed on
/// the Host only when a key, button or wheel is used with it, so that Command alone does nothing and Super is never sent.
/// Every event carries the flags, which repairs a modifier change that macOS did not report to the window.
public struct HostKeyTranslator: Sendable {
    private enum Code {
        static let leftControl: UInt16 = 29, rightControl: UInt16 = 97, leftAlt: UInt16 = 56, rightAlt: UInt16 = 100
        static let leftShift: UInt16 = 42, rightShift: UInt16 = 54, capsLock: UInt16 = 58
        static let leftMeta: UInt16 = 125, rightMeta: UInt16 = 126
        /// The order of pressing; releasing goes the other way.
        static let modifiers = [leftControl, rightControl, leftAlt, rightAlt, leftShift, rightShift]
        /// Never sent as keys of their own: they arrive as flags.
        static let states: Set<UInt16> = Set(modifiers + [capsLock, leftMeta, rightMeta])
    }

    private let terminal: Bool
    private let iso: Bool
    /// Modifiers that are down on the Mac, without Command.
    private var held: Set<UInt16> = []
    private var command = false
    /// Command was used for something: Control is down on the Host until Command is released.
    private var combining = false
    /// Keys pressed with Command.
    private var commandKeys: Set<UInt16> = []
    private var keys: [UInt16] = []
    private var buttons: [UInt16] = []
    /// Modifiers that are down on the Host.
    private var sent: Set<UInt16> = []
    private var caps: Bool?

    public init(terminal: Bool, iso: Bool) {
        self.terminal = terminal
        self.iso = iso
    }

    /// The Mac keeps these: Quit, Hide, Minimize, and moving between windows and applications.
    public static func staysWithMac(keyCode: UInt16, characters: String, flags: MacModifiers, iso: Bool) -> Bool {
        guard flags.contains(.command), !flags.contains(.control) else { return false }
        let option = flags.contains(.option), shift = flags.contains(.shift)
        // Tab, and the key above it, which cycles through the windows of an application.
        if keyCode == 48 || (!option && KeyMap.evdev(macKeyCode: keyCode, iso: iso) == 41) { return true }
        return switch characters.lowercased() {
        case "q", "m": !option && !shift
        case "h": !shift
        case "`": !option
        default: false
        }
    }

    /// The window has the keyboard: the Host gets the modifiers that are already down, and the locks.
    public mutating func focused(_ flags: MacModifiers) -> [MediaMessage] {
        caps = nil
        return modifiersChanged(flags)
    }

    /// `keyCode` is the modifier key that changed; it decides the side when the flags do not say it.
    public mutating func modifiersChanged(_ flags: MacModifiers, keyCode: UInt16? = nil) -> [MediaMessage] {
        var messages: [MediaMessage] = []
        let locked = flags.contains(.capsLock)
        if locked != caps {
            caps = locked
            // The Mac's keypad always types digits.
            messages.append(.locks(caps: locked, num: true))
        }
        let changed = keyCode.flatMap { KeyMap.evdev(macKeyCode: $0, iso: iso) }
        held =
            sides(flags, .control, (.leftControl, Code.leftControl), (.rightControl, Code.rightControl), changed)
            .union(sides(flags, .option, (.leftOption, Code.leftAlt), (.rightOption, Code.rightAlt), changed))
            .union(sides(flags, .shift, (.leftShift, Code.leftShift), (.rightShift, Code.rightShift), changed))
        if command, !flags.contains(.command) {
            // macOS does not report the release of a key while Command is down, so none may outlive Command.
            for code in keys where commandKeys.contains(code) { messages.append(.key(code: code, pressed: false)) }
            keys.removeAll { commandKeys.contains($0) }
            commandKeys = []
            combining = false
        }
        command = flags.contains(.command)
        return messages + settleModifiers()
    }

    public mutating func keyDown(keyCode: UInt16, flags: MacModifiers) -> [MediaMessage] {
        var messages = modifiersChanged(flags)
        // A key that is already down is the Mac's repeat; the Host repeats by itself.
        guard let code = KeyMap.evdev(macKeyCode: keyCode, iso: iso), !Code.states.contains(code), !keys.contains(code) else {
            return messages
        }
        if command { commandKeys.insert(code) }
        messages += useCommand()
        keys.append(code)
        messages.append(.key(code: code, pressed: true))
        return messages
    }

    public mutating func keyUp(keyCode: UInt16, flags: MacModifiers) -> [MediaMessage] {
        var messages: [MediaMessage] = []
        if let code = KeyMap.evdev(macKeyCode: keyCode, iso: iso), let index = keys.firstIndex(of: code) {
            keys.remove(at: index)
            commandKeys.remove(code)
            messages.append(.key(code: code, pressed: false))
        }
        return messages + modifiersChanged(flags)
    }

    /// `code` is an evdev button, `BTN_LEFT` is 272.
    public mutating func button(_ code: UInt16, pressed: Bool, flags: MacModifiers) -> [MediaMessage] {
        if pressed {
            var messages = modifiersChanged(flags)
            messages += useCommand()
            buttons.append(code)
            messages.append(.button(code: code, pressed: true))
            return messages
        }
        var messages: [MediaMessage] = []
        if let index = buttons.firstIndex(of: code) {
            buttons.remove(at: index)
            messages.append(.button(code: code, pressed: false))
        }
        return messages + modifiersChanged(flags)
    }

    /// What has to go before a wheel message.
    public mutating func wheel(flags: MacModifiers) -> [MediaMessage] {
        let messages = modifiersChanged(flags)
        return messages + useCommand()
    }

    /// The window lost the keyboard.
    public mutating func releaseAll() -> [MediaMessage] {
        var messages = buttons.map { MediaMessage.button(code: $0, pressed: false) }
        messages += keys.map { .key(code: $0, pressed: false) }
        buttons = []
        keys = []
        commandKeys = []
        held = []
        command = false
        combining = false
        return messages + settleModifiers()
    }

    private mutating func useCommand() -> [MediaMessage] {
        if command { combining = true }
        return settleModifiers()
    }

    /// Presses and releases what differs between what is down on the Host and what should be.
    private mutating func settleModifiers() -> [MediaMessage] {
        var wanted = held
        if combining {
            wanted.insert(Code.leftControl)
            if terminal, !commandKeys.isEmpty { wanted.insert(Code.leftShift) }
        }
        let releases = Code.modifiers.reversed().filter { sent.contains($0) && !wanted.contains($0) }
        let presses = Code.modifiers.filter { wanted.contains($0) && !sent.contains($0) }
        sent = wanted
        return releases.map { .key(code: $0, pressed: false) } + presses.map { .key(code: $0, pressed: true) }
    }

    private func sides(
        _ flags: MacModifiers, _ either: MacModifiers, _ left: (flag: MacModifiers, code: UInt16),
        _ right: (flag: MacModifiers, code: UInt16), _ changed: UInt16?
    ) -> Set<UInt16> {
        guard flags.contains(either) else { return [] }
        var codes: Set<UInt16> = []
        if flags.contains(left.flag) { codes.insert(left.code) }
        if flags.contains(right.flag) { codes.insert(right.code) }
        if !codes.isEmpty { return codes }
        // Events made by other programs may name no side.
        let before = held.intersection([left.code, right.code])
        if !before.isEmpty { return before }
        return [changed == right.code ? right.code : left.code]
    }
}
