/// The one line and tone of the menu's Windows row.
public struct WindowsPresentation: Equatable, Sendable {
    public var text: String
    public var tone: StatusLine.Tone
    /// Some window is shown on the other computer, so there is something to give back.
    public var windowsAway: Bool

    public init(_ snapshot: WindowsHelperSnapshot) {
        let status = snapshot.status
        windowsAway = (status?.taken ?? 0) + (status?.sent ?? 0) > 0
        switch status?.state {
        case nil where snapshot.stopped:
            (text, tone) = ("Stopped. Starting it again…", .attention)
        case nil:
            (text, tone) = ("Starting…", .busy)
        case .off:
            (text, tone) = ("Off", .inactive)
        case .connecting:
            (text, tone) = ("Connecting to the host…", .inactive)
        case .ready:
            let away = [
                Self.count(status?.taken ?? 0, "host window", "on this Mac"),
                Self.count(status?.sent ?? 0, "Mac window", "on the host"),
            ].compactMap { $0 }
            (text, tone) = (away.isEmpty ? "Ready" : away.joined(separator: ", "), .active)
        case .locked:
            (text, tone) = ("Unlock the host to pass windows.", .inactive)
        case .suspended:
            (text, tone) = ("Paused. " + (status?.message ?? ""), .inactive)
        case .unavailable:
            (text, tone) = (status?.message ?? "", .attention)
        }
    }

    private static func count(_ number: Int, _ what: String, _ place: String) -> String? {
        number == 0 ? nil : "\(number) \(what)\(number == 1 ? "" : "s") \(place)"
    }
}
