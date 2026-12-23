import Carbon.HIToolbox

/// Why the shortcut of the overview could not be registered.
struct HotKeyError: Error, Equatable {
    let message: String
}

/// Control-Command-O from anywhere. Carbon's registration needs no permission.
@MainActor
enum HotKey {
    private static var action: (@MainActor () -> Void)?

    /// Registers the shortcut for the life of the process.
    static func register(_ action: @escaping @MainActor () -> Void) throws(HotKeyError) {
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var handler: EventHandlerRef?
        var status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, _ in
                // Carbon delivers these on the main thread.
                MainActor.assumeIsolated { HotKey.action?() }
                return noErr
            }, 1, &pressed, nil, &handler)
        guard status == noErr else { throw HotKeyError(message: "⌃⌘O could not be set up (error \(status)).") }

        var reference: EventHotKeyRef?
        // Exclusive, so that a shortcut that another application holds is reported instead of both reacting.
        status = RegisterEventHotKey(
            UInt32(kVK_ANSI_O), UInt32(controlKey | cmdKey), EventHotKeyID(signature: 0x4469_6172, id: 1),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &reference)
        guard status == noErr else {
            RemoveEventHandler(handler)
            throw HotKeyError(
                message: status == eventHotKeyExistsErr
                    ? "⌃⌘O is used by another application. Open the overview from the Diarchy menu."
                    : "⌃⌘O could not be registered (error \(status)). Open the overview from the Diarchy menu.")
        }
        self.action = action
    }
}
